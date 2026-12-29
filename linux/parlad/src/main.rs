mod audio;
mod deliver;
mod portal;
mod session;
mod shortcut;
mod socket;
mod whisper;

use parla_core::cleanup::{self, Outcome};
use parla_core::config::{config_path, Config, Output};
use parla_core::prompt::Context;
use parla_core::text::{audio_worth_transcribing, flatten_newlines, rms};
use session::{Command, Edge, Session};
use std::future::Future;
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver};
use tokio::sync::{watch, Mutex, MutexGuard};
use tokio::task::JoinError;

/// The two refusals the pipeline can hand back instead of text. Named because
/// each is produced from two places and the *difference* between them is the
/// point: one sends the user to look at their microphone, the other at the log.
const NOTHING_HEARD: &str = "Nothing heard";
const TRANSCRIPTION_FAILED: &str = "Transcription failed — see log";
/// A job revoked by `cancel`: nothing reached the clipboard.
const CANCELLED: &str = "Cancelled — nothing copied";

type Message = (&'static str, String, deliver::Timeout);

/// How much of the result a notification body shows. A dictation is often a
/// paragraph; a toast is one line.
const PREVIEW_CHARS: usize = 60;

/// Long enough to read a preview, short enough not to sit on the user's screen.
const TOAST: deliver::Timeout = deliver::Timeout::Milliseconds(4_000);

/// Deliberately does NOT hold the `Capture`. The ring is taken under the
/// session lock, at the edge that authorises it, and the samples are handed to
/// `finish`; giving this struct a `capture` field again would make reading the
/// ring from inside the dictation task compile once more, which is exactly the
/// race the handoff removes. Absent field, `error[E0609]`.
struct App {
    cfg: Config,
    keyboard: Arc<Mutex<Option<portal::Keyboard>>>,
    transcriber: whisper::Transcriber,
    ledger: Arc<StdMutex<Ledger>>,
}

/// Job ownership. One lock, so a job passing its last ownership check and an
/// idle `cancel` cannot interleave: either the cancel lands first and the job
/// is revoked, or the job is committed and the cancel does not claim it.
#[derive(Default)]
struct Ledger {
    /// Bumped by a `cancel` while idle; a job whose epoch no longer matches is
    /// revoked.
    epoch: u64,
    /// Jobs queued or running. Up under the session lock, down by the worker.
    pending: usize,
    /// The running job passed its last check and is on its way to the
    /// clipboard. One worker, so at most one.
    committed: bool,
}

impl Ledger {
    /// A finished recording joins the queue; returns its epoch.
    fn enqueue(&mut self) -> u64 {
        self.pending += 1;
        self.epoch
    }

    /// The last ownership check. `true` commits the job to delivery.
    fn commit(&mut self, mine: u64) -> bool {
        self.committed = !is_stale(mine, self.epoch);
        self.committed
    }

    /// The worker is done with a job, whatever became of it.
    fn done(&mut self) {
        self.pending -= 1;
        self.committed = false;
    }
}

fn lock(l: &StdMutex<Ledger>) -> std::sync::MutexGuard<'_, Ledger> {
    // Nothing panics while holding it; a poisoned ledger is still accurate.
    l.lock().unwrap_or_else(|e| e.into_inner())
}

/// One finished recording. `epoch` is the ledger's when the key was released.
struct Job {
    notice: Option<deliver::OutcomeNotice>,
    epoch: u64,
    recording: audio::Recording,
}

fn is_stale(job_epoch: u64, current: u64) -> bool {
    job_epoch != current
}

/// `cancel` with nothing recording: revoke every pending job, or say there was
/// nothing to cancel. A committed job is past revoking. Called under the
/// session lock.
fn cancel_idle(ledger: &StdMutex<Ledger>) -> &'static str {
    let mut l = lock(ledger);
    if l.pending > usize::from(l.committed) {
        l.epoch += 1;
        "cancelled"
    } else {
        "ignored"
    }
}

/// The single job worker: one job at a time, in the order the recordings
/// ended, each awaited to the end — whisper included — before the next starts.
/// So the clipboard ends with the newest dictation and two whisper passes never
/// compete. `run` is the pipeline; a parameter so tests can drive this loop.
async fn work<F: Future<Output = ()>>(mut rx: UnboundedReceiver<Job>, mut run: impl FnMut(Job) -> F) {
    while let Some(job) = rx.recv().await {
        run(job).await;
    }
}

/// The ownership checks around the pipeline's two slow steps, which are
/// injected so tests can run them without a model or a clipboard. `produce`
/// is lazy: it does not start unless the job is still owned.
async fn owned<R, D: Future<Output = R>>(
    stale: impl Fn() -> bool,
    commit: impl FnOnce() -> bool,
    produce: impl Future<Output = Result<Outcome, &'static str>>,
    deliver: impl FnOnce(String) -> D,
) -> Result<(R, Outcome), &'static str> {
    if stale() {
        return Err(CANCELLED);
    }
    let out = produce.await?;
    // The last check: nothing reaches the clipboard for a revoked job, and a
    // `cancel` from here on does not claim this one.
    if !commit() {
        return Err(CANCELLED);
    }
    Ok((deliver(out.text.clone()).await, out))
}

impl App {
    /// Runs after the key is released, on the samples the socket handler took
    /// from the ring under the session lock. Handed in rather than read here:
    /// `tokio::spawn` returns long before this task is first polled, and a
    /// `mark` or a `take` landing from another connection in that window would
    /// feed whisper the wrong audio — or, for a `Cancelled`, nothing at all,
    /// reported as "Nothing heard" for speech that was captured fine.
    ///
    /// The whole pipeline's single notification is sent from here, and it is the
    /// only `notify` on this path.
    async fn finish(self: Arc<Self>, mut job: Job) {
        let notice = job.notice.take();
        let log_transcripts = self.cfg.log_transcripts;
        let (message, log) = match self.dictate(job).await {
            Ok((result, out)) => {
                let runtime = std::env::var_os("XDG_RUNTIME_DIR");
                delivered(result, out, log_transcripts, runtime.as_deref())
            }
            Err(reason) => (("Parla", reason.into(), TOAST), format!("Parla — {reason}")),
        };
        eprintln!("parlad: {log}");
        deliver::notify(message, notice);
    }

    /// Return the full result so `finish` can keep the notification and the
    /// journal separate, including when nothing reached the clipboard.
    ///
    /// Takes `Arc<Self>` rather than `&self` so the whisper pass can be moved
    /// onto a blocking thread. `transcribe` is CPU-bound C code that runs for
    /// hundreds of milliseconds to seconds; calling it directly inside a
    /// `tokio::spawn` occupies a runtime worker for its whole duration and
    /// starves everything sharing that runtime — including the once-a-second
    /// watchdog tick, which is the one thing guaranteed to be needed if a
    /// dictation goes wrong.
    async fn dictate(self: Arc<Self>, job: Job) -> Result<(deliver::Delivery, Outcome), &'static str> {
        let mine = job.epoch;
        let stale = {
            let l = self.ledger.clone();
            move || is_stale(mine, lock(&l).epoch)
        };
        let commit = || lock(&self.ledger).commit(mine);
        let produce = self.clone().produce(job.recording, stale.clone());
        let app = self.clone();
        owned(stale, commit, produce, |text| async move {
            deliver::send(&app.cfg, &text, &app.keyboard).await
        })
        .await
    }

    /// Whisper then cleanup. `stale` also aborts the whisper pass natively.
    async fn produce(
        self: Arc<Self>,
        recording: audio::Recording,
        stale: impl Fn() -> bool + Clone + Send + 'static,
    ) -> Result<Outcome, &'static str> {
        let me = self.clone();
        let abort = stale.clone();
        // One blocking section: resampling a long recording is real work too.
        let pass = move || {
            let samples = audio::resample_to_16k(&recording.samples, recording.rate);
            drop(recording);
            // An empty transcript is `transcript`'s "Nothing heard", the same refusal.
            let Ok(samples) = worth_transcribing(samples) else {
                return Ok(String::new());
            };
            // The one number that says whether the ring was marked on key-down:
            // an unmarked ring hands back everything since the last dictation,
            // so a three-second phrase arriving as thirty seconds is the symptom.
            eprintln!(
                "parlad: transcribing {:.1}s of audio",
                samples.len() as f32 / audio::TARGET_RATE as f32
            );
            me.transcriber.transcribe(&samples, &me.cfg.dictionary, abort)
        };
        let done = tokio::task::spawn_blocking(pass).await;
        let raw = transcript(stale(), done, self.cfg.log_transcripts)?;

        let ctx = Context {
            dictionary: self.cfg.dictionary.clone(),
            snippets: self.cfg.snippets.clone(),
            app_name: None, // focus oracle arrives in M2
            selection: None,
        };
        // `clean` never returns Err: on any failure it hands back the raw
        // transcript plus a reason, so the user always gets their words.
        Ok(cleanup::clean(&raw, &ctx, &self.cfg.cleanup).await)
    }
}

/// The audio the whisper pass is allowed to see, or the refusal to show
/// instead. Whisper hallucinates ("Thank you.", "you") on sub-0.4s or silent
/// buffers, so this is a guard, not a shortcut — and it sits on the data path
/// rather than beside it so that skipping it means rewiring `dictate`, not
/// deleting an `if`.
fn worth_transcribing(samples: Vec<f32>) -> Result<Vec<f32>, &'static str> {
    if audio_worth_transcribing(samples.len(), rms(&samples)) {
        Ok(samples)
    } else {
        Err(NOTHING_HEARD)
    }
}

/// Fold the whisper pass's three outcomes into either a transcript to clean or
/// the refusal to show. Separate from `dictate` because it is the part of the
/// pipeline that can be asserted without a microphone and a model, and the part
/// where a wrong answer costs the most: reporting a broken whisper as "Nothing
/// heard" sends the user to check a microphone that was working fine.
///
/// `stale` is checked first: a pass aborted by `cancel` comes back as `Err`
/// and must never read as a broken whisper.
fn transcript(
    stale: bool,
    done: Result<anyhow::Result<String>, JoinError>,
    log_transcripts: bool,
) -> Result<String, &'static str> {
    if stale {
        return Err(CANCELLED);
    }
    match done {
        // Empty is the genuine "no speech in the audio" case — the only one.
        Ok(Ok(t)) if t.is_empty() => Err(NOTHING_HEARD),
        Ok(Ok(t)) => Ok(t),
        Ok(Err(e)) => {
            eprintln!("parlad: transcription failed: {e}");
            Err(TRANSCRIPTION_FAILED)
        }
        // The blocking task panicked. Same user-facing message, different log
        // line, and never silence.
        Err(e) => {
            eprintln!("{}", task_panic("transcription", &e, log_transcripts));
            Err(TRANSCRIPTION_FAILED)
        }
    }
}

/// What the user is told once delivery has been attempted, and the line the
/// log gets. One notification carries both the typing-fallback reason and the
/// cleanup reason. Takes the delivery's own result as an argument so every
/// half can be asserted here — including the half where nothing landed
/// anywhere, the one path where the user's words exist nowhere else.
fn delivered(
    result: deliver::Delivery,
    out: Outcome,
    log_transcripts: bool,
    runtime: Option<&std::ffi::OsStr>,
) -> (Message, String) {
    use deliver::Delivery::*;
    let fallback = |why: Option<&str>| why.map(|s| format!(" (could not type — {s})")).unwrap_or_default();
    let action = match result {
        Typed => "Typed".to_string(),
        Pasted => "Pasted".to_string(),
        PasteSkipped => "Copied (not pasted — clipboard unconfirmed)".to_string(),
        PasteFallback(reason) => format!("Copied to clipboard ({reason})"),
        Copied(why) => format!("Copied{}", fallback(why)),
        Failed(e, why) => {
            // This notification may be the last complete copy of the user's
            // words: the whole text rather than a preview, and it stays up
            // until dismissed. The body says where else the text survives.
            let recovery = if log_transcripts {
                eprintln!("parlad: clipboard failed: {e}");
                "also in the log".into()
            } else if let Some(path) = keep_words(runtime, &out.text) {
                format!("also in {}", path.display())
            } else {
                "shown only here".into()
            };
            let hint = if e.is::<deliver::WlCopyFailed>() {
                " (wl-copy failed — install wl-clipboard)"
            } else {
                ""
            };
            let body = format!("{} ({recovery}){hint}{}", out.text, fallback(why));
            let message = ("Parla — clipboard failed", body, deliver::Timeout::Never);
            let log = delivery_log(&message, "clipboard failed", &out.text, log_transcripts);
            return (message, log);
        }
    };
    // `Outcome.failure` is surfaced rather than dropped: cleanup failing means
    // what was delivered is the raw transcript, and a user who is not told
    // will not know why their text reads like speech.
    let (body, status) = match &out.failure {
        Some(why) => (format!("{action} (raw — {why})"), format!("{action} (raw)")),
        None => (action.clone(), action),
    };
    let message = ("Parla", format!("{body}: {}", preview(&out.text)), TOAST);
    let log = delivery_log(&message, &status, &out.text, log_transcripts);
    (message, log)
}

fn delivery_log(message: &Message, status: &str, text: &str, log_transcripts: bool) -> String {
    if log_transcripts {
        format!("{} — {}", message.0, message.1)
    } else {
        format!("Parla — {status} — {} chars", text.chars().count())
    }
}

/// Never write through a previous file (which could be a symlink or readable
/// by others). Publish the private replacement only once it is complete.
fn keep_words(runtime: Option<&std::ffi::OsStr>, text: &str) -> Option<std::path::PathBuf> {
    use std::fs;
    use std::io::{ErrorKind, Write};
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};

    let dir = std::path::Path::new(runtime?);
    if !dir.is_absolute() {
        return None;
    }
    let dir = dir.join("parla");
    if let Err(e) = fs::DirBuilder::new().mode(0o700).create(&dir) {
        if e.kind() != ErrorKind::AlreadyExists || !dir.symlink_metadata().ok()?.is_dir() {
            return None;
        }
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).ok()?;
    }
    let path = dir.join("last-dictation.txt");
    let tmp = dir.join(format!(".last-dictation-{}", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)
        .ok()?;
    if file
        .write_all(text.as_bytes())
        .and_then(|_| fs::rename(&tmp, &path))
        .is_err()
    {
        let _ = fs::remove_file(tmp);
        return None;
    }
    Some(path)
}

/// One line, length-capped. Counted in `char`s, not bytes: a byte-indexed
/// truncation panics in the middle of any multibyte character, which for a
/// dictation daemon means the notification kills the task that produced it.
fn preview(text: &str) -> String {
    // `flatten_newlines` is already this codebase's answer to "make it one
    // line", and it collapses a whole whitespace run rather than turning each
    // newline into its own space.
    let one_line = flatten_newlines(text);
    if one_line.chars().count() <= PREVIEW_CHARS {
        return one_line;
    }
    format!("{}…", one_line.chars().take(PREVIEW_CHARS - 1).collect::<String>())
}

fn task_panic(task: &str, e: &JoinError, log_transcripts: bool) -> String {
    let detail = if log_transcripts {
        format!(": {e}")
    } else {
        String::new()
    };
    format!("parlad: {task} task panicked{detail}")
}

fn panic_line(location: Option<&std::panic::Location<'_>>) -> String {
    match location {
        Some(l) => format!("parlad: panic at {}:{}", l.file(), l.line()),
        None => "parlad: panic at unknown location".into(),
    }
}

// The default hook prints the payload before Tokio can return a JoinError.
fn private_hook(log_transcripts: bool) -> Option<fn(&std::panic::PanicHookInfo<'_>)> {
    (!log_transcripts).then_some(|info| eprintln!("{}", panic_line(info.location())))
}

// A single mutex owns the session and the stream whose mark it authorises.
struct Recorder {
    notice: deliver::RecordingNotice,
    session: Session,
    capture: Option<audio::Capture>,
    on_demand: bool,
    warned: bool,
    from_shortcut: bool,
}

impl Recorder {
    fn new(watchdog: Duration, on_demand: bool) -> Self {
        Self {
            notice: deliver::RecordingNotice::default(),
            session: Session::new(watchdog),
            capture: None,
            on_demand,
            warned: false,
            from_shortcut: false,
        }
    }

    // None is the background retry, never a reason to open an idle on-demand mic.
    fn should_open(&self, cmd: Option<Command>) -> bool {
        self.capture.is_none()
            && match cmd {
                None => !self.on_demand,
                Some(cmd) => self.on_demand && matches!(cmd, Command::Start | Command::Toggle),
            }
    }

    fn edge(&mut self, cmd: Command, now: Instant, shortcut: bool) -> Result<Edge, &'static str> {
        // A CLI command might have ended the hold and started a different take.
        if shortcut && cmd != Command::Start && !self.from_shortcut {
            return Ok(Edge::Ignored);
        }
        if self.capture.is_none() && matches!(cmd, Command::Start | Command::Toggle) {
            return Err("error: no microphone available");
        }
        let edge = self.session.handle(cmd, now);
        if edge == Edge::Began {
            self.from_shortcut = shortcut;
        }
        Ok(edge)
    }

    fn disconnect(&mut self) -> Option<(audio::Capture, bool)> {
        if !self.capture.as_ref()?.lost() {
            return None;
        }
        let discarded = self.session.handle(Command::Cancel, Instant::now()) == Edge::Cancelled;
        if discarded {
            self.notice.end(Some("Microphone disconnected — recording discarded"));
        }
        Some((self.capture.take()?, discarded))
    }

    fn expire(&mut self, now: Instant) -> (bool, Option<audio::Capture>) {
        if !self.session.watchdog_expired(now) {
            return (false, None);
        }
        self.session.handle(Command::Cancel, now);
        self.capture.as_ref().unwrap().take_since_mark();
        self.notice.end(Some("Recording timed out — discarded"));
        (true, self.release())
    }

    fn release(&mut self) -> Option<audio::Capture> {
        if self.on_demand && self.session.state() == session::State::Idle {
            return self.capture.take();
        }
        None
    }
}

async fn at_key<'a>(
    sess: &'a Mutex<Recorder>,
    cmd: Command,
    mut ready: watch::Receiver<bool>,
) -> MutexGuard<'a, Recorder> {
    // Give the first open time to complete, inside parlactl's five-second deadline.
    if matches!(cmd, Command::Start | Command::Toggle) {
        let _ = tokio::time::timeout(Duration::from_secs(3), ready.wait_for(|opened| *opened)).await;
    }
    sess.lock().await
}

async fn after_probe<'a>(
    sess: &'a Mutex<Recorder>,
    r: MutexGuard<'a, Recorder>,
    cmd: Command,
    check: impl Future<Output = ()>,
) -> Result<MutexGuard<'a, Recorder>, &'static str> {
    // The key lock excludes a second press, but the watchdog can still end this take.
    let finishing = matches!(cmd, Command::Stop | Command::Toggle) && r.session.state() == session::State::Recording;
    drop(r);
    check.await;
    let r = sess.lock().await;
    if finishing && r.session.state() == session::State::Idle {
        return Err("recording already ended");
    }
    Ok(r)
}

// Only the watchdog opens an always-on stream. Only a serialised key-down
// opens an on-demand one. Neither holds the session lock during device I/O.
async fn open(recorder: &Mutex<Recorder>, cfg: &Config) {
    let device = cfg.input_device.clone();
    let watchdog = Duration::from_secs(cfg.watchdog_secs);
    let result = tokio::task::spawn_blocking(move || audio::Capture::start(watchdog, device.as_deref())).await;
    let mut r = recorder.lock().await;
    match result.map_err(anyhow::Error::from).and_then(|v| v) {
        Ok(mic) => {
            r.capture = Some(mic);
            r.warned = false;
        }
        Err(e) if !r.warned => {
            r.warned = true;
            drop(r);
            eprintln!("parlad: microphone unavailable: {e}");
        }
        Err(_) => {}
    }
}

async fn close(lost: Option<(audio::Capture, bool)>, released: Option<audio::Capture>) {
    if lost.is_some() {
        eprintln!("parlad: microphone disconnected");
    }
    if let Some(mic) = released.or_else(|| lost.map(|(mic, _)| mic)) {
        // cpal can join a driver thread in Drop.
        let _ = tokio::task::spawn_blocking(move || drop(mic)).await;
    }
}

fn main() -> anyhow::Result<()> {
    let mut cfg = Config::default();
    if std::env::args_os().len() == 1 {
        cfg = Config::load(&config_path());
        audio::configure_input(&mut cfg.input_device);
    }
    run(cfg)
}

#[tokio::main]
async fn run(cfg: Config) -> anyhow::Result<()> {
    let mut args = std::env::args_os().skip(1);
    if let Some(command) = args.next() {
        let name = args.next();
        if command == "list-devices" && name.is_none() {
            return audio::list_devices();
        }
        if command != "fetch-model" || args.next().is_some() {
            anyhow::bail!("usage: parlad [fetch-model [NAME] | list-devices]");
        }
        let path = whisper::model_path(&Config::default());
        let name = name.as_ref().map(|n| n.to_string_lossy());
        return Ok(parla_core::fetch::model(&path, name.as_deref()).await?);
    }
    if !matches!(cfg.microphone.as_str(), "always" | "on-demand") {
        eprintln!("parlad: unknown microphone {:?}, using \"always\"", cfg.microphone);
    }
    if let Some(hook) = private_hook(cfg.log_transcripts) {
        std::panic::set_hook(Box::new(hook));
        whisper::install_private_logging();
    }
    eprintln!("parlad: {}", cleanup::destination(&cfg.cleanup));
    if cfg.watchdog_secs == 0 {
        // Session::new clamps it. Say so rather than silently rewriting the
        // user's config — that is the same silent degradation Config::load
        // refuses to do for a malformed file.
        eprintln!("parlad: watchdog_secs = 0 does not disable the watchdog; using 1s");
    }
    if cfg.watchdog_secs > audio::RING_SECS {
        // Same reasoning as the floor above, other end: `Session::new` clamps to
        // the ring's own length, because a recording allowed to outlive the ring
        // loses its opening words with nothing to show for it.
        eprintln!(
            "parlad: watchdog_secs = {} is longer than the {}s capture buffer; using {}s",
            cfg.watchdog_secs,
            audio::RING_SECS,
            audio::RING_SECS
        );
    }
    // Before the microphone on purpose. `Capture::start` goes through cpal's
    // `default_host()`, which on Linux ends in `AlsaHost::new().expect(...)` — a
    // box with no working ALSA panics there rather than returning an error. A
    // first-run user who has not downloaded the model yet would then never see
    // "whisper model not found at …", the one startup message that names both a
    // path and a fix.
    let transcriber = whisper::Transcriber::new(&whisper::model_path(&cfg), cfg.language.as_deref())?;
    let watchdog = Duration::from_secs(cfg.watchdog_secs);
    let sess = Arc::new(Mutex::new(Recorder::new(watchdog, cfg.on_demand())));
    // Preserve press/release order across a cold open, without locking out
    // the watchdog or queries. A release must never overtake its press.
    let keys = Arc::new(Mutex::new(()));
    let (initial, ready) = watch::channel(cfg.on_demand());

    let keyboard = Arc::new(Mutex::new(None));
    if cfg.output == Output::Paste {
        // Reserve before spawning so an immediate allow-paste cannot race restoration.
        let mut slot = keyboard.clone().try_lock_owned().expect("new keyboard slot");
        tokio::spawn(async move {
            match portal::grant(true).await {
                Ok(session) => *slot = session,
                Err(e) => eprintln!("parlad: could not restore paste permission: {e}"),
            }
        });
    }
    let app = Arc::new(App {
        cfg,
        keyboard,
        transcriber,
        ledger: Arc::default(),
    });

    let (jobs, rx) = unbounded_channel::<Job>();
    let worker = app.clone();
    tokio::spawn(work(rx, move |job| {
        let app = worker.clone();
        async move {
            // Spawned and awaited: a panic ends this job, not the queue.
            if let Err(e) = tokio::spawn(app.clone().finish(job)).await {
                eprintln!("{}", task_panic("dictation", &e, app.cfg.log_transcripts));
            }
            lock(&app.ledger).done();
        }
    }));

    // Watchdog: sway drops the --release edge if another key is pressed while
    // the hotkey is held (sway#6456), so a stop may never arrive.
    let watch = sess.clone();
    let owner = app.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        let mut retry = false;
        loop {
            tick.tick().await;
            retry = !retry;
            let mut r = watch.lock().await;
            let lost = r.disconnect();
            let (expired, released) = r.expire(Instant::now());
            let reopen = retry && lost.is_none() && r.should_open(None);
            let probe = r.capture.as_ref().and_then(audio::Capture::probe);
            drop(r);
            if let Some(probe) = probe.filter(|_| retry) {
                tokio::task::spawn_blocking(probe);
            }
            close(lost, released).await;
            if reopen {
                open(&watch, &owner.cfg).await;
                initial.send_replace(true);
            }
            if expired {
                eprintln!("parlad: watchdog fired, discarding recording");
            }
        }
    });

    let control = app.clone();
    let dispatch = move |cmd: Command, from_shortcut: bool| {
        let sess = sess.clone();
        let app = control.clone();
        let keys = keys.clone();
        let ready = ready.clone();
        let jobs = jobs.clone();
        async move {
            if cmd == Command::Status {
                return format!("{:?}", sess.lock().await.session.state());
            }
            let _key = keys.lock().await;
            let mut r = at_key(&sess, cmd, ready).await;
            let probe = r.capture.as_ref().and_then(audio::Capture::probe);
            if r.should_open(Some(cmd)) {
                drop(r);
                open(&sess, &app.cfg).await;
                r = sess.lock().await;
            } else if let Some(probe) = probe.filter(|_| cmd != Command::Cancel) {
                let check = async {
                    let _ = tokio::task::spawn_blocking(probe).await;
                };
                r = match after_probe(&sess, r, cmd, check).await {
                    Ok(r) => r,
                    Err(reply) => return reply.into(),
                };
            }
            let lost = r.disconnect();
            // The ring operations happen under the same lock that authorised
            // them. The session mutex serialises the state *transitions*, and
            // the ring is the state those transitions are about — released in
            // between, another connection can slip a `Finished` in ahead of this
            // one's `mark()` and hand whisper the ring's whole idle tail (up to
            // five minutes of room noise on the first dictation after startup),
            // or a `Cancelled` can empty the ring out from under a `Finished`
            // that has been spawned but not yet polled.
            //
            // Nothing below awaits: `mark` is one store, `take_since_mark` is a
            // memcpy, and an unbounded `send` never waits. The watchdog waits
            // for that copy and nothing more — never for whisper.
            let edge = r.edge(cmd, Instant::now(), from_shortcut);
            let capture = || r.capture.as_ref().expect("recording without a microphone");
            let reply = match edge {
                Err(reason) => reason,
                Ok(Edge::Began) => {
                    capture().mark();
                    if app.cfg.recording_notice {
                        r.notice.begin(Duration::from_secs(
                            app.cfg.watchdog_secs.clamp(1, audio::RING_SECS) + 2,
                        ));
                    }
                    "recording"
                }
                Ok(Edge::Finished) => {
                    // Reply immediately so parlactl (and the compositor) never
                    // block on whisper; do the work behind it, on the samples
                    // taken here rather than on whatever the ring happens to
                    // hold once that task is scheduled.
                    let job = Job {
                        epoch: lock(&app.ledger).enqueue(),
                        recording: capture().take_since_mark(),
                        notice: r.notice.processing(),
                    };
                    // The worker task owns the receiver for the daemon's life.
                    jobs.send(job).expect("job worker stopped");
                    "processing"
                }
                Ok(Edge::Cancelled) => {
                    capture().take_since_mark(); // discard
                    r.notice.end(None);
                    "cancelled"
                }
                // Pending jobs need a cancel of their own while idle; a cancel
                // while recording discards only the recording.
                Ok(Edge::Ignored) if cmd == Command::Cancel && !from_shortcut => cancel_idle(&app.ledger),
                Ok(Edge::Ignored) => "ignored",
            };
            let released = r.release();
            drop(r);
            close(lost, released).await;
            if edge.is_err() {
                deliver::notify(("Parla", "No microphone available".into(), TOAST), None);
            }
            reply.into()
        }
    };

    let key = dispatch.clone();
    let on_key = move |cmd| key(cmd, true);
    let binding = shortcut::restore(on_key.clone());
    let path = socket::socket_path();
    eprintln!("parlad: listening on {}", path.display());
    socket::serve(&path, move |line| {
        let binding = binding.clone();
        let on_key = on_key.clone();
        let dispatch = dispatch.clone();
        let app = app.clone();
        async move {
            if line.trim() == "bind-key" {
                return shortcut::bind(&binding, on_key).await;
            }
            // The `error:` prefix is the wire contract parlactl keys off to exit
            // non-zero; keep the two in step.
            if line.trim() == "allow-paste" {
                if app.cfg.output != Output::Paste {
                    return r#"error: set output = "paste" and restart parlad first"#.into();
                }
                let Ok(mut slot) = app.keyboard.try_lock() else {
                    return "error: paste is busy, try again shortly".into();
                };
                if portal::Keyboard::active(&mut slot).is_some() {
                    return "Paste already enabled".into();
                }
                return match portal::grant(false).await {
                    Ok(session) => {
                        *slot = session;
                        "Paste enabled".into()
                    }
                    Err(e) => format!("error: could not enable paste: {e}"),
                };
            }
            let Ok(cmd) = line.trim().parse::<Command>() else {
                return format!("error: unknown command {:?}", line.trim());
            };
            dispatch(cmd, false).await
        }
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shortcut_release_and_disconnect_leave_a_separate_cli_recording_alone() {
        for (cmd, expected) in [(Command::Stop, Edge::Finished), (Command::Cancel, Edge::Cancelled)] {
            let mut r = Recorder::new(Duration::from_secs(30), false);
            r.capture = Some(audio::Capture::fake());
            let now = Instant::now();
            let end = now + Duration::from_secs(1);
            assert_eq!(r.edge(Command::Start, now, true), Ok(Edge::Began));
            assert_eq!(r.edge(cmd, end, true), Ok(expected));
            assert_eq!(r.edge(Command::Start, end, false), Ok(Edge::Began));
            assert_eq!(r.edge(Command::Start, end, true), Ok(Edge::Ignored));
            assert_eq!(r.edge(cmd, end, true), Ok(Edge::Ignored));
            assert_eq!(r.session.state(), session::State::Recording);
        }
    }

    #[tokio::test]
    async fn first_press_waits_for_the_open_and_a_missing_input_still_refuses() {
        for cmd in [Command::Start, Command::Toggle] {
            let sess = Mutex::new(Recorder::new(Duration::from_secs(30), false));
            let (opened, ready) = watch::channel(false);
            let press = at_key(&sess, cmd, ready.clone());
            tokio::pin!(press);
            tokio::select! {
                biased;
                _ = &mut press => panic!("start raced microphone startup"),
                _ = std::future::ready(()) => {}
            }
            sess.lock().await.capture = Some(audio::Capture::fake());
            opened.send_replace(true);
            assert_eq!(press.await.edge(cmd, Instant::now(), false), Ok(Edge::Began));
            let missing = Mutex::new(Recorder::new(Duration::from_secs(30), false));
            assert!(at_key(&missing, cmd, ready)
                .await
                .edge(cmd, Instant::now(), false)
                .is_err());
        }
    }

    #[tokio::test]
    async fn finishing_after_a_slow_probe_never_restarts_an_expired_take() {
        for cmd in [Command::Toggle, Command::Stop] {
            for expires in [false, true] {
                let now = Instant::now();
                let sess = Mutex::new(Recorder::new(Duration::from_secs(2), false));
                let mut r = sess.lock().await;
                r.capture = Some(audio::Capture::fake());
                r.edge(Command::Start, now, false).unwrap();
                let end = now + Duration::from_secs(if expires { 3 } else { 1 });
                let check = async { assert_eq!(sess.lock().await.expire(end).0, expires) };
                let edge = after_probe(&sess, r, cmd, check)
                    .await
                    .and_then(|mut r| r.edge(cmd, end, false));
                assert_eq!(
                    edge,
                    if expires {
                        Err("recording already ended")
                    } else {
                        Ok(Edge::Finished)
                    }
                );
                assert_eq!(sess.lock().await.session.state(), session::State::Idle);
            }
        }
    }

    #[tokio::test]
    async fn on_demand_watchdog_releases_only_an_expired_recording() {
        let now = Instant::now();
        let mut r = Recorder::new(Duration::from_secs(2), true);
        r.capture = Some(audio::Capture::fake());
        r.edge(Command::Start, now, false).unwrap();
        assert!(r.expire(now + Duration::from_secs(1)).1.is_none());
        assert!(r.expire(now + Duration::from_secs(3)).1.is_some());
        assert!(r.capture.is_none());
    }

    #[test]
    fn missing_microphone_refuses_start_then_retries_and_records() {
        let mut r = Recorder::new(Duration::from_secs(30), false);
        let now = Instant::now();
        for cmd in [Command::Start, Command::Toggle] {
            assert!(r.edge(cmd, now, false).unwrap_err().starts_with("error:"));
            assert_eq!(r.session.state(), session::State::Idle);
            assert!(r.should_open(None));
        }
        r.capture = Some(audio::Capture::fake());
        assert!(!r.should_open(None));
        assert_eq!(r.edge(Command::Start, now, false), Ok(Edge::Began));
        assert_eq!(
            r.edge(Command::Stop, now + Duration::from_secs(1), false),
            Ok(Edge::Finished)
        );
        assert!(r.release().is_none());
        assert!(r.capture.is_some());
    }

    #[tokio::test]
    async fn a_disconnect_discards_only_an_active_recording_and_only_once() {
        let unavailable = Err(cpal::Error::new(cpal::ErrorKind::HostUnavailable));
        for (active, result) in [(false, Ok(false)), (true, Ok(false)), (true, unavailable)] {
            let mut r = Recorder::new(Duration::from_secs(30), false);
            r.capture = Some(audio::Capture::fake());
            if active {
                r.edge(Command::Start, Instant::now(), false).unwrap();
            }
            r.capture.as_ref().unwrap().checked(Ok(true));
            assert!(r.disconnect().is_none());
            r.capture.as_ref().unwrap().checked(result);
            assert_eq!(r.disconnect().unwrap().1, active);
            assert!(r.disconnect().is_none());
            assert_eq!(r.session.state(), session::State::Idle);
            assert!(r.should_open(None));
            assert_eq!(r.edge(Command::Stop, Instant::now(), false), Ok(Edge::Ignored));
        }
    }

    #[test]
    fn on_demand_opens_only_to_begin_and_releases_on_every_end() {
        for end in [Command::Cancel, Command::Stop, Command::Toggle] {
            let mut r = Recorder::new(Duration::from_secs(30), true);
            assert!(!r.should_open(None));
            assert!(!r.should_open(Some(Command::Stop)));
            assert!(r.should_open(Some(Command::Start)));
            assert!(r.should_open(Some(Command::Toggle)));
            r.capture = Some(audio::Capture::fake());
            let now = Instant::now();
            assert_eq!(r.edge(Command::Start, now, false), Ok(Edge::Began));
            assert!(!r.should_open(Some(Command::Start)));
            assert!(r.release().is_none());
            r.edge(end, now + Duration::from_secs(1), false).unwrap();
            assert!(r.release().is_some());
            assert!(!r.should_open(None));
        }
    }

    fn outcome(text: &str, failure: Option<&str>) -> Outcome {
        Outcome {
            text: text.to_string(),
            failure: failure.map(str::to_string),
        }
    }

    #[test]
    fn a_transcript_with_speech_in_it_is_passed_through() {
        assert_eq!(
            transcript(false, Ok(Ok("hello there".into())), false),
            Ok("hello there".into())
        );
    }

    #[test]
    fn an_empty_transcript_is_the_only_nothing_heard() {
        assert_eq!(transcript(false, Ok(Ok(String::new())), false), Err("Nothing heard"));
    }

    #[test]
    fn a_broken_whisper_is_never_reported_as_silence() {
        // The whole reason `transcribe` returns Result. "Nothing heard" tells
        // the user their microphone was silent; if the model actually errored,
        // they would spend the evening in their audio settings. The message
        // names where the detail is, because the notification cannot carry it.
        let e = transcript(false, Ok(Err(anyhow::anyhow!("failed to decode the recording"))), false);
        assert_eq!(e, Err("Transcription failed — see log"));
        assert_ne!(e, Err("Nothing heard"));
    }

    #[tokio::test]
    async fn a_panicking_whisper_task_still_tells_the_user_something() {
        // A JoinError cannot be constructed by hand, so this makes a real one.
        // Silence here would be the worst outcome in the pipeline: the key was
        // released, the audio is gone, and nothing at all happened.
        let panicked =
            tokio::task::spawn_blocking(|| -> anyhow::Result<String> { panic!("whisper segfaulted in spirit") }).await;
        let e = panicked.as_ref().unwrap_err();
        assert_eq!(task_panic("dictation", e, false), "parlad: dictation task panicked");
        assert!(task_panic("dictation", e, true).contains("whisper segfaulted in spirit"));
        let l = std::panic::Location::caller();
        assert_eq!(
            panic_line(Some(l)),
            format!("parlad: panic at {}:{}", file!(), l.line())
        );
        assert_eq!(panic_line(None), "parlad: panic at unknown location");
        assert!(private_hook(false).is_some());
        assert!(private_hook(true).is_none());
        assert_eq!(
            transcript(false, panicked, false),
            Err("Transcription failed — see log")
        );
    }

    #[test]
    fn an_aborted_pass_is_cancelled_not_failed() {
        let aborted = transcript(true, Ok(Err(anyhow::anyhow!("aborted"))), false);
        assert_eq!(aborted, Err(CANCELLED));
        assert_eq!(transcript(true, Ok(Ok("late text".into())), false), Err(CANCELLED));
    }

    #[test]
    fn a_job_is_stale_only_once_the_epoch_moves() {
        assert!(!is_stale(3, 3));
        assert!(is_stale(3, 4));
    }

    #[test]
    fn cancel_while_idle_revokes_pending_jobs_or_is_ignored() {
        let ledger = StdMutex::new(Ledger {
            epoch: 7,
            ..Ledger::default()
        });
        assert_eq!(cancel_idle(&ledger), "ignored");
        assert_eq!(lock(&ledger).epoch, 7);
        lock(&ledger).pending = 2;
        assert_eq!(cancel_idle(&ledger), "cancelled");
        assert_eq!(lock(&ledger).epoch, 8, "bumped exactly once");
    }

    #[tokio::test]
    async fn a_cancel_during_the_clipboard_handoff_does_not_claim_the_job() {
        // The job passed its last check; while the handoff is suspended a
        // cancel arrives. It must not answer "cancelled" for text that lands.
        let ledger = StdMutex::new(Ledger::default());
        let mine = lock(&ledger).enqueue();
        let reply = std::cell::Cell::new("");
        let msg = owned(
            || is_stale(mine, lock(&ledger).epoch),
            || lock(&ledger).commit(mine),
            async { Ok(outcome("kept", None)) },
            |_| async {
                tokio::task::yield_now().await;
                reply.set(cancel_idle(&ledger));
                deliver::Delivery::Copied(None)
            },
        )
        .await;
        let (copied, out) = msg.unwrap();
        assert_eq!(delivered(copied, out, false, None).0 .1, "Copied: kept");
        assert_eq!(reply.get(), "ignored");
        lock(&ledger).done();
        assert_eq!(cancel_idle(&ledger), "ignored", "nothing left pending");
    }

    fn job(epoch: u64, len: usize) -> Job {
        Job {
            notice: None,
            epoch,
            recording: audio::Recording {
                samples: vec![0.0; len],
                rate: audio::TARGET_RATE,
            },
        }
    }

    /// Drives `work` with a pipeline that runs the real `owned` checks around
    /// a fake whisper (which yields, so the next job could start if it were
    /// allowed to) and a recording clipboard.
    async fn run_jobs(jobs: Vec<Job>, bump_during: Option<u64>) -> (Vec<String>, Vec<String>) {
        let log = Arc::new(StdMutex::new(Vec::new()));
        let copied = Arc::new(StdMutex::new(Vec::new()));
        let ledger = Arc::new(StdMutex::new(Ledger::default()));
        let (tx, rx) = unbounded_channel();
        for job in jobs {
            tx.send(job).unwrap();
        }
        drop(tx);
        let (l, c, e) = (log.clone(), copied.clone(), ledger.clone());
        work(rx, move |job: Job| {
            let (log, copied, ledger) = (l.clone(), c.clone(), e.clone());
            async move {
                let id = job.recording.samples.len();
                let mine = job.epoch;
                let produce = async {
                    log.lock().unwrap().push(format!("start {id}"));
                    tokio::task::yield_now().await;
                    if bump_during == Some(id as u64) {
                        lock(&ledger).epoch += 1; // cancel lands mid-whisper
                    }
                    tokio::task::yield_now().await;
                    log.lock().unwrap().push(format!("end {id}"));
                    Ok(Outcome {
                        text: format!("text {id}"),
                        failure: None,
                    })
                };
                let deliver = |t: String| async move {
                    copied.lock().unwrap().push(t);
                    deliver::Delivery::Copied(None)
                };
                let stale = || is_stale(mine, lock(&ledger).epoch);
                let _ = owned(stale, || lock(&ledger).commit(mine), produce, deliver).await;
            }
        })
        .await;
        let out = (log.lock().unwrap().clone(), copied.lock().unwrap().clone());
        out
    }

    #[tokio::test]
    async fn jobs_run_one_at_a_time_in_recording_order() {
        let jobs = vec![job(0, 1), job(0, 2)];
        let (log, copied) = run_jobs(jobs, None).await;
        assert_eq!(log, ["start 1", "end 1", "start 2", "end 2"]);
        assert_eq!(copied, ["text 1", "text 2"]);
    }

    #[tokio::test]
    async fn a_job_revoked_mid_whisper_never_reaches_the_clipboard() {
        // Job 2 was made after the cancel (epoch 1), so it still delivers.
        let jobs = vec![job(0, 1), job(1, 2)];
        let (log, copied) = run_jobs(jobs, Some(1)).await;
        assert_eq!(log, ["start 1", "end 1", "start 2", "end 2"]);
        assert_eq!(copied, ["text 2"]);
    }

    #[tokio::test]
    async fn a_revoked_job_reports_cancelled_and_never_runs_whisper() {
        let ran = std::cell::Cell::new(false);
        let msg = owned(
            || true,
            || panic!("committed a revoked job"),
            async {
                ran.set(true);
                Ok(outcome("x", None))
            },
            |_| async { panic!("delivered a revoked job") },
        )
        .await;
        assert_eq!(msg.unwrap_err(), CANCELLED);
        assert!(!ran.get());
    }

    #[test]
    fn typing_and_fallback_share_the_cleanup_notification() {
        use deliver::Delivery::*;
        let text = "Café at six?";
        let message = |result, why| delivered(result, outcome(text, why), false, None).0 .1;
        assert_eq!(message(Pasted, None), "Pasted: Café at six?");
        assert_eq!(
            message(PasteFallback("paste failed"), None),
            "Copied to clipboard (paste failed): Café at six?"
        );
        assert_eq!(message(Typed, None), "Typed: Café at six?");
        assert_eq!(message(Typed, Some("offline")), "Typed (raw — offline): Café at six?");
        assert_eq!(
            message(Copied(Some("wtype is not installed")), None),
            "Copied (could not type — wtype is not installed): Café at six?"
        );
        let why = "wtype failed, part may have been typed";
        let body = message(Copied(Some(why)), Some("offline"));
        assert!(body.contains(why) && body.contains("raw — offline"));
        let body = message(Failed(anyhow::anyhow!("no display"), Some(why)), None);
        assert!(body.contains(text) && body.contains(why));
    }

    #[tokio::test]
    async fn revoked_after_transcription_never_types() {
        let msg = owned(
            || false,
            || false,
            async { Ok(outcome("Café at six?", None)) },
            |_| async { panic!("typed a revoked dictation") },
        )
        .await;
        assert_eq!(msg.unwrap_err(), CANCELLED);
    }

    #[test]
    fn a_clean_result_is_announced_as_copied() {
        assert_eq!(
            delivered(
                deliver::Delivery::Copied(None),
                outcome("Ship it on Friday.", None),
                false,
                None
            )
            .0,
            ("Parla", "Copied: Ship it on Friday.".to_string(), TOAST)
        );
    }

    #[test]
    fn a_cleanup_failure_is_named_in_the_notification_rather_than_swallowed() {
        // `clean` never returns Err — it hands back the raw transcript plus a
        // reason. Dropping the reason leaves the user with unpunctuated speech
        // on the clipboard and no idea that cleanup is misconfigured.
        assert_eq!(
            delivered(
                deliver::Delivery::Copied(None),
                outcome("ship it friday", Some("no API key")),
                false,
                None
            )
            .0,
            ("Parla", "Copied (raw — no API key): ship it friday".to_string(), TOAST)
        );
    }

    #[test]
    fn delivered_logs_count_the_full_text_without_the_preview_unless_requested() {
        let text = "é".repeat(80);
        let ((_, body, _), log) = delivered(deliver::Delivery::Copied(None), outcome(&text, None), false, None);
        assert_eq!(log, "Parla — Copied — 80 chars");
        assert_eq!(body, format!("Copied: {}", preview(&text)));
        let (_, log) = delivered(deliver::Delivery::Copied(None), outcome(&text, None), true, None);
        assert_eq!(log, format!("Parla — {body}"));
        let (_, log) = delivered(
            deliver::Delivery::Copied(None),
            outcome(&text, Some("no API key")),
            false,
            None,
        );
        assert_eq!(log, "Parla — Copied (raw) — 80 chars");
    }

    #[test]
    fn delivered_recovers_only_failed_copies_and_replaces_the_private_file() {
        use std::fs;
        use std::os::unix::fs::{symlink, PermissionsExt};

        let root = std::env::temp_dir().join(format!("parla-recovery-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let runtime = Some(root.as_os_str());
        let dir = root.join("parla");
        let path = dir.join("last-dictation.txt");
        let failed = || deliver::Delivery::Failed(anyhow::anyhow!("clipboard error"), None);
        let text = "Private address\n".repeat(8);
        let out = || outcome(&text, None);
        delivered(deliver::Delivery::Copied(None), out(), false, runtime);
        delivered(failed(), out(), true, runtime);
        assert!(!dir.exists());
        let ((_, body, timeout), log) = delivered(failed(), out(), false, runtime);
        assert_eq!(body, format!("{text} (also in {})", path.display()));
        assert_eq!(timeout, deliver::Timeout::Never);
        assert_eq!(log, "Parla — clipboard failed — 128 chars");
        assert_eq!(fs::read_to_string(&path).unwrap(), text);
        assert_eq!(dir.metadata().unwrap().permissions().mode() & 0o777, 0o700);
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        let old = root.join("old");
        fs::rename(&path, &old).unwrap();
        symlink(&old, &path).unwrap();
        let tmp = dir.join(format!(".last-dictation-{}", std::process::id()));
        symlink(&old, &tmp).unwrap();
        assert_eq!(keep_words(runtime, "occupied"), None);
        fs::remove_file(tmp).unwrap();
        assert_eq!(keep_words(runtime, "new"), Some(path.clone()));
        assert_eq!(fs::read_to_string(&path).unwrap(), "new");
        assert_eq!(fs::read_to_string(&old).unwrap(), text);
        assert_eq!(dir.metadata().unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o600);
        fs::remove_file(&path).unwrap();
        fs::create_dir(&path).unwrap();
        assert_eq!(keep_words(runtime, "cannot replace a directory"), None);
        assert_eq!(dir.read_dir().unwrap().count(), 1);
        fs::remove_dir_all(&dir).unwrap();
        symlink(&root, &dir).unwrap();
        for base in [None, Some("".as_ref()), runtime] {
            let ((_, body, _), _) = delivered(failed(), out(), false, base);
            assert_eq!(body, format!("{text} (shown only here)"));
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn wl_copy_hint_is_fixed_and_keeps_recovery_and_typing_warnings() {
        let message = |e| {
            let failed = deliver::Delivery::Failed(e, Some("wtype failed"));
            delivered(failed, outcome("Private", None), false, None).0
        };
        assert_eq!(
            message(anyhow::anyhow!("sensitive detail")).1,
            "Private (shown only here) (could not type — wtype failed)"
        );
        let (_, body, timeout) = message(anyhow::Error::msg(deliver::WlCopyFailed).context("sensitive detail"));
        assert_eq!(
            body,
            "Private (shown only here) (wl-copy failed — install wl-clipboard) (could not type — wtype failed)"
        );
        assert_eq!(timeout, deliver::Timeout::Never);
    }

    #[test]
    fn a_failed_clipboard_is_loud_and_hands_back_the_whole_text() {
        // The worst case in the pipeline: the words exist nowhere else, so the
        // notification is the last copy. A preview here would truncate the
        // user's dictation into oblivion, and silence would lose it outright.
        let long = "one two three four five six seven eight nine ten eleven twelve";
        assert!(long.chars().count() > PREVIEW_CHARS);
        let ((summary, body, timeout), log) = delivered(
            deliver::Delivery::Failed(anyhow::anyhow!("no wayland display"), None),
            outcome(long, None),
            true,
            None,
        );
        assert_eq!(log, format!("Parla — clipboard failed — {long} (also in the log)"));
        assert_eq!(summary, "Parla — clipboard failed");
        assert!(
            body.starts_with(long),
            "the untruncated text is the only copy left: {body}"
        );
        assert!(body.contains("log"), "no recovery route offered: {body}");
        // ...and it must not time out. Four seconds is not enough to read a
        // paragraph out of a toast, let alone retype one.
        assert_eq!(timeout, deliver::Timeout::Never);
        assert_ne!(timeout, TOAST);
    }

    #[test]
    fn silence_and_clipped_taps_never_reach_whisper() {
        // Whisper hallucinates "Thank you." on both. 6400 samples is the 0.4s
        // floor; 1e-4 RMS is the loudness floor.
        assert_eq!(worth_transcribing(vec![0.0; 16_000]), Err("Nothing heard"));
        assert_eq!(worth_transcribing(vec![0.5; 6_399]), Err("Nothing heard"));
        assert_eq!(worth_transcribing(Vec::new()), Err("Nothing heard"));
        // ...and a real second of speech goes straight through, untouched.
        assert_eq!(worth_transcribing(vec![0.5; 16_000]), Ok(vec![0.5; 16_000]));
    }

    #[test]
    fn a_preview_short_enough_to_fit_is_left_alone() {
        assert_eq!(preview("short one"), "short one");
        // Exactly at the limit still fits — no ellipsis for a text that is whole.
        let exact = "x".repeat(PREVIEW_CHARS);
        assert_eq!(preview(&exact), exact);
    }

    #[test]
    fn a_long_preview_is_cut_to_the_limit_including_the_ellipsis() {
        let long = "y".repeat(PREVIEW_CHARS + 40);
        let p = preview(&long);
        assert_eq!(p.chars().count(), PREVIEW_CHARS);
        assert!(p.ends_with('…'), "{p}");
        assert!(long.starts_with(p.trim_end_matches('…')));
    }

    #[test]
    fn a_multi_line_dictation_previews_as_one_line() {
        // A notification body that keeps its newlines is a wall of text in a
        // toast; two paragraphs must not become a blank line either.
        assert_eq!(preview("first item\n\nsecond item"), "first item second item");
    }

    #[test]
    fn a_multibyte_preview_is_cut_between_characters_not_inside_one() {
        // Byte-indexed truncation panics here, inside the dictation task — the
        // notification would kill the thing that produced it.
        let long = "é".repeat(PREVIEW_CHARS + 10);
        assert_eq!(preview(&long).chars().count(), PREVIEW_CHARS);
    }
}
