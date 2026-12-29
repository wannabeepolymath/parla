use parla_core::text::flatten_newlines;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use wl_clipboard_rs::copy::{MimeType, Options, Source};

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

/// Keep the typing failure even if the clipboard fails too. A paste or a
/// retry could duplicate the part that reached the focused window.
pub enum Delivery {
    Typed,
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

pub async fn send(output: &str, text: &str) -> Delivery {
    let limit = TYPE_BASE + Duration::from_millis(text.chars().count() as u64 * TYPE_MS_PER_CHAR);
    send_with(output, text, Command::new("wtype"), limit, to_clipboard).await
}

async fn send_with(
    output: &str,
    text: &str,
    command: Command,
    limit: Duration,
    copy: impl AsyncFnOnce(&str) -> anyhow::Result<()>,
) -> Delivery {
    let fallback = if output != "type" {
        None
    } else {
        // wtype maps controls to keys like Return, Tab and BackSpace.
        // Treat them like line breaks so aligned printable spaces survive.
        let line = flatten_newlines(&text.replace(char::is_control, "\n"));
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
/// The selection is served by that thread for as long as **this process**
/// lives — it is not a fork, and it does not outlive the daemon.
pub async fn to_clipboard(text: &str) -> anyhow::Result<()> {
    let text = text.to_string();
    let prepare = move || {
        let mut opts = Options::new();
        opts.foreground(true);
        Ok(opts.prepare_copy(Source::Bytes(text.into_bytes().into_boxed_slice()), MimeType::Text)?)
    };
    // Nobody listens for errors once serving; the selection is ours until taken.
    handoff(HANDOVER_TIMEOUT, prepare, |copy| drop(copy.serve())).await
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

/// Fire-and-forget. `notify_rust::show()` is a BLOCKING D-Bus round trip, so it
/// runs on a blocking thread rather than inline: a wedged notification daemon
/// must never stall the hotkey path or occupy a tokio worker. Handling that here
/// rather than at each call site means no caller can get it wrong.
/// Requires a tokio runtime context — both call sites are async.
pub fn notify(summary: &str, body: &str, timeout: Timeout) {
    let (summary, body) = (summary.to_string(), body.to_string());
    tokio::task::spawn_blocking(move || {
        // A missing notification daemon must never take down a dictation.
        if notify_rust::Notification::new()
            .summary(&summary)
            .body(&body)
            .appname("Parla")
            .timeout(timeout)
            .show()
            .is_err()
        {
            eprintln!("parlad: notify failed: D-Bus notification unavailable");
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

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

    #[tokio::test]
    async fn typing_sends_one_line_on_stdin_and_leaves_the_clipboard_alone() {
        let cmd = script(r#"[ "$0 $*" = '-s 20 -' ] && [ "$(cat)" = 'Café at six? See you there. 😊' ]"#);
        let r = send_with("type", WORDS, cmd, HANDOVER_TIMEOUT, async |_| panic!("copied")).await;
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
        let r = send_with("type", text, cmd, HANDOVER_TIMEOUT, async |_| panic!("copied")).await;
        assert!(matches!(r, Delivery::Typed));
    }

    #[tokio::test]
    async fn clipboard_and_typing_fallback_keep_the_original_controls() {
        let text = "Monday\tCafé\rTuesday\tOffice\r\n";
        for mode in ["clipboard", "type"] {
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
        for mode in ["clipboard", "typo"] {
            let r = send_with(mode, WORDS, script("cat >/dev/null"), HANDOVER_TIMEOUT, copied).await;
            assert!(matches!(r, Delivery::Copied(None)));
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
            let r = send_with("type", WORDS, cmd, HANDOVER_TIMEOUT, copied).await;
            assert!(matches!(r, Delivery::Copied(Some(why)) if why == reason));
        }
    }

    #[tokio::test]
    async fn a_failed_clipboard_retains_the_typing_warning() {
        let r = send_with("type", WORDS, script("exit 1"), HANDOVER_TIMEOUT, async |text| {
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
        let r = send_with("type", &text, cmd, Duration::from_millis(500), async |original| {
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
