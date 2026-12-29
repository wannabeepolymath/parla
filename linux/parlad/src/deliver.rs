use crate::{portal::Keyboard, Message};
use notify_rust::NotificationHandle;
use parla_core::config::{Config, Output};
use parla_core::text::flatten_newlines;
use std::future::Future;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::sync::oneshot;
use tokio::time::timeout;
use wl_clipboard_rs::copy::{Error as CopyError, MimeType, Options, Source};

/// Re-exported so the pipeline can say how long a notification stays up without
/// taking a direct dependency on the notification crate.
pub use notify_rust::Timeout;

/// Longest the pipeline waits for the compositor to take the selection. An
/// *absent* compositor errors in microseconds; a *wedged* one never answers at
/// all, and an unbounded wait there means `dictate` never returns, no
/// notification ever fires, and the transcript is lost in silence — the one
/// outcome this pipeline exists to prevent. Generous, because it is not a
/// latency budget: anything under it is invisible, and past it the desktop has
/// bigger problems than this dictation.
const HANDOVER_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug)]
pub struct WlCopyFailed;

impl std::fmt::Display for WlCopyFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("wl-copy failed")
    }
}

/// Keep the typing failure even if the clipboard fails too. A paste or a
/// retry could duplicate the part that reached the focused window.
pub enum Delivery {
    Typed,
    Pasted,
    PasteSkipped,
    PasteFallback(&'static str),
    Copied(Option<&'static str>),
    Failed(anyhow::Error, Option<&'static str>),
}

// wtype 0.4 (main.c:345–357) takes two Wayland round trips and two 2 ms
// sleeps per character, at most ~250/s. Headless sway + foot on an arm64
// VM typed 2,000 characters in 9.9 s (~202/s at load 5), 21.8 s (~92/s
// at load 7.6) and 42.6 s (~47/s) during parallel builds. Real hardware is
// unmeasured. Allow 20/s plus startup slack: timing out can leave half
// a dictation in the focused window, but a wedged typer must free the queue.
const TYPE_BASE: Duration = Duration::from_secs(10);
const TYPE_MS_PER_CHAR: u64 = 50;

// wtype 0.4 main.c:530–535,421–435: -s runs after the initial keymap,
// before stdin uploads its own map and starts typing (400–415). VM mitigation
// only: without a delay, prefixes went missing in 3/50 and 1/100 foot runs
// and 2/50 wev runs (6/200). Including loaded foot (0/50) gives 6/250.
// Loaded wev separately missed text twice in 50 runs. With either 20 or
// 100 ms, foot matched 100/100 without deliberate load.
// Under load both delays mismatched 2/100: one late tail crossed the 150 ms
// capture window into the next sample, 20 ms added 16 spaces once and
// 100 ms left one sample empty. A successful exit cannot guarantee delivery.
const WTYPE_DELAY_MS: &str = "20";

// wl-copy can exit before its popup gives keyboard focus back. On headless
// Mutter 46, 60 copies each in GTK and foot took up to 22.3 ms to refocus.
// One real dictation took 107 ms. Allow extra time under load, never retry.
const WL_COPY_REFOCUS: Duration = Duration::from_millis(250);

#[derive(Debug, PartialEq)]
enum Publisher {
    Native,
    WlCopy,
}

fn single_line(text: &str) -> String {
    // Controls could submit a form or switch fields. Keep printable spacing.
    flatten_newlines(&text.replace(char::is_control, "\n"))
}

pub async fn send(cfg: &Config, text: &str, keyboard: &tokio::sync::Mutex<Option<Keyboard>>) -> Delivery {
    if cfg.output == Output::Paste {
        // Never wait for a permission dialog on the delivery path.
        let mut slot = keyboard.try_lock().ok();
        let paste = slot
            .as_deref_mut()
            .and_then(Keyboard::active)
            .map(|k| k.paste(cfg.paste_keys));
        let result = paste_with(text, paste, publish, read_selection).await;
        if let (Some(mut slot), Delivery::PasteFallback(_)) = (slot, &result) {
            *slot = None;
        }
        return result;
    }
    let limit = TYPE_BASE + Duration::from_millis(text.chars().count() as u64 * TYPE_MS_PER_CHAR);
    send_with(cfg.output, text, Command::new("wtype"), limit, to_clipboard).await
}

async fn paste_with(
    text: &str,
    paste: Option<impl Future<Output = anyhow::Result<()>>>,
    copy: impl AsyncFnOnce(&str) -> anyhow::Result<Publisher>,
    mut read: impl AsyncFnMut(usize) -> Option<Vec<u8>>,
) -> Delivery {
    let line;
    let contents = if paste.is_some() {
        line = single_line(text);
        &line
    } else {
        text
    };
    let publisher = match copy(contents).await {
        Ok(publisher) => publisher,
        Err(e) => return Delivery::Failed(e, None),
    };
    let Some(paste) = paste else {
        return Delivery::PasteFallback("run parlactl allow-paste");
    };
    if publisher == Publisher::WlCopy {
        tokio::time::sleep(WL_COPY_REFOCUS).await;
    } else {
        // The native handoff can complete before serve() flushes the selection.
        // Read one extra byte so a matching prefix never counts as a match.
        let ready = async {
            while read(contents.len() + 1).await.as_deref() != Some(contents.as_bytes()) {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        };
        if timeout(Duration::from_secs(1), ready).await.is_err() {
            return Delivery::PasteSkipped;
        }
    }
    match paste.await {
        Ok(()) => Delivery::Pasted,
        Err(_) => Delivery::PasteFallback("paste failed, check before pasting"),
    }
}

async fn read_selection(limit: usize) -> Option<Vec<u8>> {
    use std::io::Read;
    use wl_clipboard_rs::paste::{get_contents, ClipboardType, MimeType, Seat};

    tokio::task::spawn_blocking(move || {
        let (pipe, _) = get_contents(ClipboardType::Regular, Seat::Unspecified, MimeType::Text).ok()?;
        let mut bytes = Vec::new();
        pipe.take(limit as u64).read_to_end(&mut bytes).ok()?;
        Some(bytes)
    })
    .await
    .ok()
    .flatten()
}

async fn send_with(
    output: Output,
    text: &str,
    command: Command,
    limit: Duration,
    copy: impl AsyncFnOnce(&str) -> anyhow::Result<()>,
) -> Delivery {
    let fallback = if output != Output::Type {
        None
    } else {
        let line = single_line(text);
        match type_text(command, &line, limit).await {
            Ok(()) => return Delivery::Typed,
            Err(why) => Some(why),
        }
    };
    match copy(text).await {
        Ok(()) => Delivery::Copied(fallback),
        Err(e) => Delivery::Failed(e, fallback),
    }
}

async fn type_text(mut command: Command, text: &str, limit: Duration) -> Result<(), &'static str> {
    // argv is public in /proc. Keep the transcript on stdin.
    let mut child = command
        // In the C locale, wtype exits successfully at the first non-ASCII byte.
        .env("LC_ALL", "C.UTF-8")
        .args(["-s", WTYPE_DELAY_MS, "-"])
        .stdin(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| match e.kind() {
            std::io::ErrorKind::NotFound => "wtype is not installed",
            _ => "could not start wtype",
        })?;
    // Include writing in the deadline: a child that never reads can fill
    // the pipe before we even reach wait(). wait() closes stdin for EOF.
    let run = async {
        child
            .stdin
            .as_mut()
            .expect("piped stdin")
            .write_all(text.as_bytes())
            .await?;
        child.wait().await
    };
    match tokio::time::timeout(limit, run).await {
        Ok(Ok(status)) if status.success() => Ok(()),
        Ok(_) => Err("wtype failed, part may have been typed"),
        Err(_) => {
            let _ = child.kill().await;
            Err("wtype timed out, part may have been typed")
        }
    }
}

async fn to_clipboard(text: &str) -> anyhow::Result<()> {
    publish(text).await.map(drop)
}

/// Hands the text to the Wayland clipboard.
///
/// Async because the Wayland handshake is not: opening the connection, binding
/// the globals and the roundtrip are sub-millisecond against a healthy
/// compositor and unbounded against a wedged one, which is the same defect
/// already fixed for whisper and for `notify`. So it runs on a thread of its
/// own, behind `HANDOVER_TIMEOUT`, and a helper that panics comes back as an
/// ordinary clipboard failure rather than taking the dictation with it.
///
/// `foreground(true)` + `prepare_copy` rather than `copy`: `copy` publishes on
/// a helper thread that outlives a timeout and lands the text whenever the
/// compositor wakes — over the next dictation, or over whatever the user
/// copied since. `prepare_copy` only *queues* `set_selection`; nothing reaches
/// the compositor until `serve` flushes it, and `handoff` decides first.
///
/// The native selection lives in this process. Without data-control, wl-copy
/// can briefly take focus and fork a separate process to serve the selection.
async fn publish(text: &str) -> anyhow::Result<Publisher> {
    let bytes = text.as_bytes().to_vec().into_boxed_slice();
    let prepare = move || {
        let mut opts = Options::new();
        opts.foreground(true);
        Ok(opts.prepare_copy(Source::Bytes(bytes), MimeType::Text)?)
    };
    // Nobody listens for errors once serving; the selection is ours until taken.
    let native = handoff(HANDOVER_TIMEOUT, prepare, |copy| drop(copy.serve())).await;
    copy_fallback(native, text, Command::new("wl-copy"), HANDOVER_TIMEOUT).await
}

async fn copy_fallback(
    native: anyhow::Result<()>,
    text: &str,
    mut cmd: Command,
    limit: Duration,
) -> anyhow::Result<Publisher> {
    let Err(error) = native else {
        return Ok(Publisher::Native);
    };
    if !matches!(
        error.downcast_ref::<CopyError>(),
        Some(CopyError::MissingProtocol {
            name: "ext-data-control, or wlr-data-control",
            version: 1
        })
    ) {
        return Err(error);
    }

    // Default wl-copy forks. Its serving process must not hold our output pipes.
    let mut child = cmd
        // MIME detection can mistake a dictation starting with "From " for a mailbox.
        .args(["--type", "text/plain;charset=utf-8"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| anyhow::Error::msg(WlCopyFailed))?;
    let run = async {
        child
            .stdin
            .as_mut()
            .expect("piped stdin")
            .write_all(text.as_bytes())
            .await?;
        child.wait().await
    };
    match tokio::time::timeout(limit, run).await {
        Ok(Ok(status)) if status.success() => Ok(Publisher::WlCopy),
        Ok(_) => Err(anyhow::Error::msg(WlCopyFailed)),
        Err(_) => {
            let _ = child.kill().await;
            Err(anyhow::Error::msg(WlCopyFailed))
        }
    }
}

/// Runs `prepare` on its own thread, then `publish` — unless the caller gave
/// up first. Exactly one side flips `live`: the thread (publish, answer Ok) or
/// the timeout (abandon, answer Err). An abandoned handoff is dropped
/// unpublished, so a late compositor never sees it.
async fn handoff<P>(
    timeout: Duration,
    prepare: impl FnOnce() -> anyhow::Result<P> + Send + 'static,
    publish: impl FnOnce(P) + Send + 'static,
) -> anyhow::Result<()> {
    let live = Arc::new(AtomicBool::new(true));
    let (tx, mut rx) = tokio::sync::oneshot::channel();
    let mine = live.clone();
    std::thread::spawn(move || match prepare() {
        Err(e) => drop(tx.send(Err(e))),
        Ok(p) if mine.swap(false, Ordering::SeqCst) => {
            drop(tx.send(Ok(())));
            publish(p);
        }
        Ok(_) => {} // abandoned
    });
    let died = |_| anyhow::anyhow!("the clipboard helper died");
    match tokio::time::timeout(timeout, &mut rx).await {
        Ok(answer) => answer.unwrap_or_else(|e| Err(died(e))),
        Err(_) if live.swap(false, Ordering::SeqCst) => Err(anyhow::anyhow!(
            "the compositor did not take the clipboard within {timeout:?}"
        )),
        // The thread won the race and is publishing; its Ok is already sent.
        Err(_) => rx.await.unwrap_or_else(|e| Err(died(e))),
    }
}

const BUS_LIMIT: Duration = Duration::from_secs(2);
const UNAVAILABLE: &str = "parlad: notify failed: D-Bus notification unavailable";

async fn replace(
    old: Option<NotificationHandle>,
    message: Option<Message>,
    outcome: bool,
) -> Option<NotificationHandle> {
    if let Some((summary, body, expiry)) = message {
        let mut note = notify_rust::Notification::new();
        note.appname("Parla").summary(summary).body(&body).timeout(expiry);
        let original = old.as_ref().map_or(0, NotificationHandle::id);
        let mut target = original;
        loop {
            note.id(target);
            match timeout(BUS_LIMIT, note.show_async()).await {
                Ok(Ok(handle)) => {
                    if target != original && handle.id() != original {
                        break; // The fresh outcome is visible. Now close the old notice.
                    }
                    return Some(handle);
                }
                // A late reply can mean the only copy of the dictation is
                // already on screen. Neither close it nor send it again, and
                // forget the id: a late Processing must not replace the outcome.
                Err(_) => {
                    eprintln!("{UNAVAILABLE}");
                    return None;
                }
                Ok(Err(_)) if outcome && target != 0 => target = 0,
                Ok(Err(_)) => {
                    eprintln!("{UNAVAILABLE}");
                    break;
                }
            }
        }
    }
    if let Some(handle) = old {
        if timeout(BUS_LIMIT, handle.close_async()).await.is_err() {
            eprintln!("{UNAVAILABLE}");
        }
    }
    None
}

pub type OutcomeNotice = oneshot::Sender<Message>;

pub fn notify(message: Message, pending: Option<OutcomeNotice>) {
    if let Some(tx) = pending {
        let _ = tx.send(message);
    } else {
        tokio::spawn(replace(None, Some(message), true));
    }
}

// Order a new Recording after the previous close or replacement, never after
// transcription. Only the job for that take can replace its Processing notice.
#[derive(Default)]
pub struct RecordingNotice {
    active: Option<oneshot::Sender<(Message, Option<oneshot::Receiver<Message>>)>>,
    previous: Option<tokio::task::JoinHandle<()>>,
}

impl RecordingNotice {
    pub fn begin(&mut self, expiry: Duration) {
        let (tx, mut rx) = oneshot::channel();
        self.active = Some(tx);
        let previous = self.previous.take();
        self.previous = Some(tokio::spawn(async move {
            if let Some(task) = previous {
                let _ = task.await;
            }
            // The take may have ended while the previous call was in flight.
            let (handle, end) = match rx.try_recv() {
                Err(oneshot::error::TryRecvError::Empty) => {
                    let notice = ("Parla", "Recording".into(), expiry.into());
                    (replace(None, Some(notice), false).await, rx.await.ok())
                }
                ready => (None, ready.ok()),
            };
            let (message, result) = end.map(|(m, r)| (Some(m), r)).unwrap_or_default();
            let handle = replace(handle, message, result.is_none()).await;
            if let Some(result) = result {
                tokio::spawn(async move { replace(handle, result.await.ok(), true).await });
            }
        }));
    }

    pub fn processing(&mut self) -> Option<OutcomeNotice> {
        let active = self.active.take()?;
        let (tx, rx) = oneshot::channel();
        let message = ("Parla", "Processing".into(), Timeout::Milliseconds(30_000));
        active.send((message, Some(rx))).ok()?;
        Some(tx)
    }

    pub fn end(&mut self, reason: Option<&str>) {
        let active = self.active.take();
        if let Some(reason) = reason {
            let message = ("Parla", reason.to_owned(), crate::TOAST);
            if let Some(tx) = active {
                let _ = tx.send((message, None));
            } else {
                notify(message, None);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn only_a_finished_take_hands_its_notice_to_the_job() {
        let mut notice = RecordingNotice::default();
        assert!(notice.processing().is_none());
        let (tx, mut rx) = oneshot::channel();
        notice.active = Some(tx);
        let job = notice.processing().unwrap();
        let (message, outcome) = rx.try_recv().unwrap();
        assert_eq!(message, ("Parla", "Processing".into(), Timeout::Milliseconds(30_000)));
        notify(("Parla", "Nothing heard".into(), crate::TOAST), Some(job));
        assert_eq!(outcome.unwrap().try_recv().unwrap().1, "Nothing heard");
        let (tx, mut rx) = oneshot::channel();
        notice.active = Some(tx);
        notice.end(None);
        assert_eq!(rx.try_recv().unwrap_err(), oneshot::error::TryRecvError::Closed);
    }

    const WORDS: &str = "Café at six?\n\n  See you there. 😊";

    fn script(body: &str) -> Command {
        let mut cmd = Command::new("sh");
        cmd.args(["-c", body]);
        cmd
    }

    async fn copied(text: &str) -> anyhow::Result<()> {
        assert_eq!(text, WORDS);
        Ok(())
    }

    fn missing_control() -> anyhow::Result<()> {
        Err(CopyError::MissingProtocol {
            name: "ext-data-control, or wlr-data-control",
            version: 1,
        }
        .into())
    }

    #[tokio::test]
    async fn wl_copy_gets_the_exact_text_only_on_stdin() {
        let mut cmd = script(
            r#"[ "$#" = 2 ] && [ "$1" = --type ] && [ "$2" = 'text/plain;charset=utf-8' ] || exit 1
[ "$(cat && printf .)" = 'Café at six?

  See you there. 😊.' ]"#,
        );
        cmd.arg("wl-copy"); // sh -c takes $0 before it starts counting arguments in $#.
        let publisher = copy_fallback(missing_control(), WORDS, cmd, HANDOVER_TIMEOUT)
            .await
            .unwrap();
        assert_eq!(publisher, Publisher::WlCopy);
    }

    #[tokio::test]
    async fn wl_copy_skips_native_success_and_unrelated_errors() {
        let publisher = copy_fallback(Ok(()), WORDS, script("exit 1"), HANDOVER_TIMEOUT)
            .await
            .unwrap();
        assert_eq!(publisher, Publisher::Native);
        for error in [
            CopyError::NoSeats,
            CopyError::MissingProtocol {
                name: "other",
                version: 1,
            },
        ] {
            let result = copy_fallback(Err(error.into()), WORDS, script("cat >/dev/null"), HANDOVER_TIMEOUT).await;
            assert!(result.unwrap_err().is::<CopyError>());
        }
    }

    #[tokio::test]
    async fn wl_copy_missing_or_nonzero_keeps_the_install_hint() {
        for cmd in [Command::new("/nonexistent/wl-copy"), script("cat >/dev/null; exit 7")] {
            let error = copy_fallback(missing_control(), WORDS, cmd, HANDOVER_TIMEOUT)
                .await
                .unwrap_err();
            assert!(error.is::<WlCopyFailed>());
        }
    }

    #[tokio::test]
    async fn wl_copy_timeout_kills_the_child_even_during_a_blocked_write() {
        let dir = std::env::temp_dir().join(format!("parla-copy-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let mut cmd = script("echo $$ > pid; exec sleep 5");
        cmd.current_dir(&dir);
        let long = "x".repeat(5_000_000);
        let run = copy_fallback(missing_control(), &long, cmd, Duration::from_millis(500));
        let error = tokio::time::timeout(Duration::from_secs(3), run)
            .await
            .unwrap()
            .unwrap_err();
        assert!(error.is::<WlCopyFailed>());
        let pid = std::fs::read_to_string(dir.join("pid")).unwrap();
        std::fs::remove_dir_all(dir).unwrap();
        assert!(!std::path::Path::new(&format!("/proc/{}", pid.trim())).exists());
    }

    #[tokio::test]
    async fn typing_sends_one_line_on_stdin_and_leaves_the_clipboard_alone() {
        let cmd = script(r#"[ "$0 $*" = '-s 20 -' ] && [ "$(cat)" = 'Café at six? See you there. 😊' ]"#);
        let r = send_with(Output::Type, WORDS, cmd, HANDOVER_TIMEOUT, async |_| panic!("copied")).await;
        assert!(matches!(r, Delivery::Typed));
    }

    #[tokio::test]
    async fn typing_uses_utf8_even_in_the_c_locale() {
        let mut cmd = script(r#"[ "$(locale charmap)" = UTF-8 ] && [ "$(cat)" = 'Meet at Café — 東京 at six.' ]"#);
        cmd.env("LC_ALL", "C");
        type_text(cmd, "Meet at Café — 東京 at six.", HANDOVER_TIMEOUT)
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn typing_flattens_controls_but_keeps_printable_spacing() {
        let text = "Café  at six?\rMeet\tme \u{8}\u{1b}\u{7f} by\u{85}the\0door. 😊";
        let cmd = script(r#"[ "$(cat)" = 'Café  at six? Meet me by the door. 😊' ]"#);
        let r = send_with(Output::Type, text, cmd, HANDOVER_TIMEOUT, async |_| panic!("copied")).await;
        assert!(matches!(r, Delivery::Typed));
    }

    #[tokio::test]
    async fn clipboard_and_typing_fallback_keep_the_original_controls() {
        let text = "Monday\tCafé\rTuesday\tOffice\r\n";
        for mode in [Output::Clipboard, Output::Type] {
            let r = send_with(mode, text, script("exit 1"), HANDOVER_TIMEOUT, async |copied| {
                assert_eq!(copied, text);
                Ok(())
            })
            .await;
            assert!(matches!(r, Delivery::Copied(_)));
        }
    }

    #[tokio::test]
    async fn clipboard_mode_skips_typing_and_keeps_paragraphs() {
        let r = send_with(
            Output::Clipboard,
            WORDS,
            script("cat >/dev/null"),
            HANDOVER_TIMEOUT,
            copied,
        )
        .await;
        assert!(matches!(r, Delivery::Copied(None)));
        let missing = None::<std::future::Ready<anyhow::Result<()>>>;
        let r = paste_with(
            WORDS,
            missing,
            async |text| {
                copied(text).await?;
                Ok(Publisher::WlCopy)
            },
            async |_| panic!("read without permission"),
        )
        .await;
        assert!(matches!(r, Delivery::PasteFallback("run parlactl allow-paste")));
    }

    #[tokio::test]
    async fn paste_checks_only_the_native_selection_before_sending_keys() {
        for (publisher, matches) in [
            (Publisher::Native, false),
            (Publisher::Native, true),
            (Publisher::WlCopy, true),
        ] {
            let native = publisher == Publisher::Native;
            let mut sent = false;
            let mut reads = 0;
            let result = paste_with(
                WORDS,
                Some(async {
                    sent = true;
                    Ok(())
                }),
                async move |_| Ok(publisher),
                async |limit| {
                    assert!(native);
                    reads += 1;
                    let mut bytes = single_line(WORDS).into_bytes();
                    assert_eq!(limit, bytes.len() + 1);
                    if !matches || reads == 1 {
                        bytes.push(b'!');
                    }
                    Some(bytes)
                },
            )
            .await;
            assert_eq!(sent, matches);
            assert_eq!(reads >= 2, native);
            assert!(matches!(
                (matches, result),
                (true, Delivery::Pasted) | (false, Delivery::PasteSkipped)
            ));
        }
    }

    #[tokio::test]
    async fn paste_waits_for_copy_and_never_retries() {
        let attempted = std::cell::Cell::new(0);
        let published = std::cell::Cell::new(false);
        for (copy_ok, chord_ok) in [(false, true), (true, false), (true, true)] {
            published.set(false);
            attempted.set(0);
            let keys = async {
                assert!(published.get());
                attempted.set(attempted.get() + 1);
                anyhow::ensure!(chord_ok);
                Ok(())
            };
            let result = paste_with(
                WORDS,
                Some(keys),
                async |text| {
                    assert_eq!(text, "Café at six? See you there. 😊");
                    anyhow::ensure!(copy_ok);
                    published.set(true);
                    Ok(Publisher::Native)
                },
                async |_| Some(single_line(WORDS).into_bytes()),
            )
            .await;
            assert_eq!(attempted.get(), u8::from(copy_ok));
            assert!(matches!(
                (copy_ok, chord_ok, result),
                (false, _, Delivery::Failed(_, None))
                    | (true, false, Delivery::PasteFallback(_))
                    | (true, true, Delivery::Pasted)
            ));
        }
    }

    #[tokio::test]
    async fn missing_or_failed_typer_copies_the_original_and_says_why() {
        for (cmd, reason) in [
            (Command::new("/nonexistent/wtype"), "wtype is not installed"),
            (Command::new("/"), "could not start wtype"),
            (
                script("cat >/dev/null; exit 1"),
                "wtype failed, part may have been typed",
            ),
        ] {
            let r = send_with(Output::Type, WORDS, cmd, HANDOVER_TIMEOUT, copied).await;
            assert!(matches!(r, Delivery::Copied(Some(why)) if why == reason));
        }
    }

    #[tokio::test]
    async fn a_failed_clipboard_retains_the_typing_warning() {
        let r = send_with(Output::Type, WORDS, script("exit 1"), HANDOVER_TIMEOUT, async |text| {
            assert_eq!(text, WORDS);
            anyhow::bail!("no display")
        })
        .await;
        assert!(matches!(r, Delivery::Failed(e, Some(why))
            if e.to_string() == "no display" && why.contains("part may have been typed")));
    }

    #[tokio::test]
    async fn a_stalled_typer_is_killed_before_fallback_even_if_the_pipe_fills() {
        let dir = std::env::temp_dir().join(format!("parla-typer-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let mut cmd = script("echo $$ > pid; exec sleep 5");
        cmd.current_dir(&dir);
        let text = WORDS.repeat(50_000);
        let r = send_with(Output::Type, &text, cmd, Duration::from_millis(500), async |original| {
            assert_eq!(original, text);
            let pid = std::fs::read_to_string(dir.join("pid")).unwrap();
            assert!(!std::path::Path::new(&format!("/proc/{}", pid.trim())).exists());
            Ok(())
        })
        .await;
        std::fs::remove_dir_all(dir).unwrap();
        assert!(matches!(
            r,
            Delivery::Copied(Some("wtype timed out, part may have been typed"))
        ));
    }

    #[tokio::test]
    async fn an_abandoned_handoff_never_publishes() {
        let (release, wait) = mpsc::channel::<()>();
        let (published, saw) = mpsc::channel::<()>();
        let prepare = move || {
            wait.recv().ok(); // a wedged compositor that wakes after the timeout
            anyhow::Ok(())
        };
        let r = handoff(Duration::from_millis(20), prepare, move |()| {
            published.send(()).unwrap()
        })
        .await;
        assert!(r.is_err(), "timed out");
        release.send(()).unwrap();
        assert!(
            saw.recv_timeout(Duration::from_millis(500)).is_err(),
            "published after the caller gave up"
        );
    }

    #[tokio::test]
    async fn a_prompt_handoff_publishes_and_reports_ok() {
        let (published, saw) = mpsc::channel::<()>();
        let r = handoff(
            Duration::from_secs(5),
            || anyhow::Ok(()),
            move |()| published.send(()).unwrap(),
        )
        .await;
        assert!(r.is_ok());
        saw.recv_timeout(Duration::from_secs(1)).unwrap();
    }
}
