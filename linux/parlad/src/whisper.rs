use anyhow::Context;
use parla_core::config::Config;
use parla_core::text::{select_prompt_terms, strip_non_speech};
use std::path::{Path, PathBuf};
use whisper_rs::{get_lang_id, FullParams, GGMLLogLevel, SamplingStrategy, WhisperContext, WhisperContextParameters};

// whisper-rs-sys sets WHISPER_DEBUG in dev builds. The decoder then logs
// each prompt and output token even with print_realtime disabled.
fn diagnostic(level: GGMLLogLevel) -> bool {
    matches!(level, GGMLLogLevel::Warn | GGMLLogLevel::Error)
}

pub fn install_private_logging() {
    use std::ffi::{c_char, c_uint, c_void, CStr};
    use std::io::Write;

    unsafe extern "C" fn log(level: c_uint, text: *const c_char, _: *mut c_void) {
        if diagnostic(level.into()) && !text.is_null() {
            // SAFETY: whisper.cpp and ggml pass a NUL-terminated message valid during this call.
            let bytes = unsafe { CStr::from_ptr(text) }.to_bytes();
            let _ = std::io::stderr().write_all(bytes);
        }
    }

    // SAFETY: installed once before creating any context. No borrowed user
    // data, UTF-8 conversion or panic on a failed write across the C boundary.
    unsafe { whisper_rs::set_log_callback(Some(log), std::ptr::null_mut()) }
}

/// Whisper's own default (`whisper.cpp:5953`), re-asserted explicitly rather
/// than left to omission so that changing it is a visible diff instead of an
/// invisible addition. Temperature fallback is the only guardrail against
/// greedy decoding falling into a repetition loop; the macOS build produced
/// "same sentence × 28" in the wild the one time it was disabled. Zero here
/// turns it off.
const TEMPERATURE_INC: f32 = 0.2;

/// Zero means "use the model's full encoder window" (`whisper.cpp:921`).
/// Restricting it to the clip length collapses one-word clips into garbage and
/// triggers multi-second retry storms, so it is pinned rather than tuned.
const AUDIO_CTX_FULL_WINDOW: i32 = 0;

// `FullParams` exposes no getters, so neither setting can be read back and
// asserted at runtime. Pinning them as constants and checking them here makes
// the regression `error: evaluation of constant value failed` at build time
// rather than a test that someone could delete alongside the setter.
const _: () = {
    assert!(
        TEMPERATURE_INC > 0.0,
        "temperature_inc of 0 disables whisper's only guardrail against greedy-decode repetition loops"
    );
    assert!(
        AUDIO_CTX_FULL_WINDOW == 0,
        "a non-zero audio_ctx restricts whisper's encoder window to the clip length"
    );
};

/// Pure, so it can be tested without mutating process env (cargo runs tests on
/// parallel threads, where set_var races every other test). An exported-but-empty
/// XDG_DATA_HOME counts as unset, per the XDG basedir spec — otherwise it yields
/// a *relative* model path and a daemon whose CWD is `/` looks in the wrong
/// place. Deliberately the same shape as `config::config_path_from`; keep them
/// consistent.
pub fn default_model_path(xdg_data_home: Option<&std::ffi::OsStr>, home: &std::ffi::OsStr) -> PathBuf {
    let base = match xdg_data_home.filter(|x| !x.is_empty()) {
        Some(x) => PathBuf::from(x),
        None => PathBuf::from(home).join(".local/share"),
    };
    base.join("parla/models/ggml-base.en.bin")
}

pub fn model_path(cfg: &Config) -> PathBuf {
    if let Some(p) = &cfg.whisper_model {
        return p.clone();
    }
    default_model_path(
        std::env::var_os("XDG_DATA_HOME").as_deref(),
        &std::env::var_os("HOME").unwrap_or_default(),
    )
}

/// Dictionary terms become whisper's initial_prompt, which biases decoding
/// toward those spellings. Whisper keeps only the last `capacity` prompt
/// tokens, so whole terms are selected in saved order against that budget
/// instead of letting the decoder silently cut the highest-priority ones.
fn prompt_from(dictionary: &[String], capacity: usize, count: impl Fn(&str) -> usize) -> Option<String> {
    let selected = select_prompt_terms(dictionary, capacity, count);
    (!selected.is_empty()).then(|| selected.join(", "))
}

/// Leave headroom for the rest of the daemon, same as the macOS build: never
/// fewer than 4 (whisper is unusably slow below that) and never more than 8
/// (past which base.en stops scaling and just starves the tokio runtime).
fn threads(available: usize) -> i32 {
    available.saturating_sub(2).clamp(4, 8) as i32
}

/// Whisper returns one string per segment, each already carrying its own
/// leading space, so they concatenate with no separator. The trim is what makes
/// `strip_non_speech` see `"[BLANK_AUDIO]"` rather than `" [BLANK_AUDIO]"`, and
/// an empty return becomes `Ok("")` — Task 8's "Nothing heard", as distinct from
/// the `Err` a broken whisper produces. So this is the function that decides
/// whether silence reaches the clipboard.
fn assemble(segments: &[String]) -> String {
    strip_non_speech(segments.concat().trim())
}

/// The language whisper decodes as, decided once at startup. Omitted stays
/// `"en"` on every model, today's behaviour; `"auto"` is the opt-in. A code is
/// pinned only when the loaded model has that language token: on a
/// 51865-vocabulary model id 99 (`yue`) is the translate token. Anything
/// unusable degrades loudly to the default, like `Config::load` does.
/// `lang_id` is `get_lang_id(requested)`, looked up by the caller.
pub fn resolve_language(
    multilingual: bool,
    requested: Option<&str>,
    lang_id: Option<i32>,
    language_count: i32,
) -> String {
    let fallback = |why: &str| {
        eprintln!("parlad: language = {requested:?} {why}; decoding as English");
        "en".to_string()
    };
    match requested {
        None | Some("en") => "en".into(),
        Some(_) if !multilingual => fallback("needs a multilingual model"),
        Some("auto") => "auto".into(),
        Some(code) => match lang_id {
            Some(id) if id < language_count => code.into(),
            _ => fallback("is not a language this model knows"),
        },
    }
}

pub struct Transcriber {
    ctx: WhisperContext,
    language: String,
}

// Task 8 shares `Transcriber` across tokio tasks inside an `Arc<App>`.
const _: () = {
    const fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<Transcriber>();
};

fn missing_model_hint(model: &Path) -> &'static str {
    if model == model_path(&Config::default()) {
        "Run `parlad fetch-model` to download the default model."
    } else {
        "Fix or remove the `whisper_model` setting in your config."
    }
}

impl Transcriber {
    pub fn new(model: &Path, language: Option<&str>) -> anyhow::Result<Self> {
        if !model.exists() {
            anyhow::bail!(
                "whisper model not found at {}\n{}",
                model.display(),
                missing_model_hint(model)
            );
        }
        // `new_with_params` takes `AsRef<Path>`, so the path goes through as
        // bytes — no `to_string_lossy` to mangle a non-UTF-8 model path.
        let ctx = WhisperContext::new_with_params(model, WhisperContextParameters::default())?;
        // `get_lang_id` panics on an interior NUL; such a value is simply unknown.
        // `"auto"` is not a language, and whisper.cpp would log it as unknown.
        let lang_id = language
            .filter(|l| *l != "auto" && !l.contains('\0'))
            .and_then(get_lang_id);
        let count = ctx.token_translate() - ctx.token_sot() - 1;
        let language = resolve_language(ctx.is_multilingual(), language, lang_id, count);
        Ok(Self { ctx, language })
    }

    /// whisper.cpp `max_prompt_ctx = n_text_ctx / 2`, minus the `[prev]` token.
    fn prompt_capacity(&self) -> usize {
        (self.ctx.n_text_ctx() / 2 - 1).max(0) as usize
    }

    /// The `text.len().max(1)` buffer is mandatory: whisper-rs 0.16 `tokenize`
    /// calls `set_len` on any negative return but -1, so a short buffer is UB.
    /// A token consumes at least one byte, so this buffer always fits.
    /// `usize::MAX` on error means the term is never admitted.
    fn count_tokens(&self, text: &str) -> usize {
        self.ctx
            .tokenize(text, text.len().max(1))
            .map(|t| t.len())
            .unwrap_or(usize::MAX)
    }

    pub fn initial_prompt(&self, dictionary: &[String]) -> Option<String> {
        prompt_from(dictionary, self.prompt_capacity(), |t| self.count_tokens(t))
    }

    /// `Ok("")` means whisper ran and found no speech. `Err` means whisper
    /// itself failed. Collapsing the two into an empty string would report a
    /// broken transcriber to the user as "Nothing heard", which is the silent
    /// degradation the whole pipeline is built to avoid.
    ///
    /// Takes the dictionary rather than a prompt so tokenizing it runs here,
    /// on the caller's blocking thread, not on a tokio worker.
    ///
    /// `should_abort` is polled by whisper during the pass; returning true ends
    /// it early with an `Err` the caller must not report as a failure.
    pub fn transcribe(
        &self,
        samples: &[f32],
        dictionary: &[String],
        should_abort: impl FnMut() -> bool + 'static,
    ) -> anyhow::Result<String> {
        let initial_prompt = self.initial_prompt(dictionary);
        let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
        params.set_print_progress(false);
        params.set_print_realtime(false);
        params.set_print_special(false);
        params.set_no_timestamps(true);
        params.set_n_threads(threads(
            std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4),
        ));
        params.set_temperature_inc(TEMPERATURE_INC);
        params.set_audio_ctx(AUDIO_CTX_FULL_WINDOW);
        // Always explicit: whisper's implicit default is "en" today, and
        // detect-only (`set_detect_language`) returns without transcribing.
        params.set_language(Some(&self.language));
        params.set_translate(false);
        // ponytail: F must be `Box<dyn FnMut>`. whisper-rs 0.16's trampoline
        // casts its user data to `*mut F` but stores a `Box<dyn FnMut>` there,
        // so any other F is read with the wrong layout. The box is never freed
        // (one small leak per dictation); drop the Box once whisper-rs fixes it.
        let should_abort: Box<dyn FnMut() -> bool> = Box::new(should_abort);
        params.set_abort_callback_safe::<_, Box<dyn FnMut() -> bool>>(should_abort);
        if let Some(p) = &initial_prompt {
            params.set_initial_prompt(p);
        }

        let mut state = self
            .ctx
            .create_state()
            .context("whisper failed to create a decoding state")?;
        state
            .full(params, samples)
            .context("whisper failed to decode the recording")?;

        let mut segments = Vec::new();
        for seg in state.as_iter() {
            // `to_str_lossy`, not `to_str`: one bad byte would otherwise drop
            // the whole segment, losing a sentence of the user's dictation with
            // nothing to show for it. Not an `Err` either — the rest of the
            // transcript is still good, and discarding it would be worse than
            // handing back what survived plus a journal line naming the gap.
            match seg.to_str_lossy() {
                Ok(s) => segments.push(s.into_owned()),
                Err(e) => eprintln!("parlad: whisper segment {} unreadable: {e}", seg.segment_index()),
            }
        }
        Ok(assemble(&segments))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use parla_core::config::Config;

    #[test]
    fn private_logging_keeps_only_native_warnings_and_errors() {
        use GGMLLogLevel::*;
        assert!(diagnostic(Warn));
        assert!(diagnostic(Error));
        for level in [Debug, Info, Cont, None, Unknown(99)] {
            assert!(!diagnostic(level));
        }
    }

    #[test]
    fn model_path_prefers_the_configured_value() {
        let cfg = Config {
            whisper_model: Some("/models/custom.bin".into()),
            ..Default::default()
        };
        assert_eq!(model_path(&cfg), std::path::PathBuf::from("/models/custom.bin"));
    }

    #[test]
    fn model_path_defaults_under_xdg_data_home() {
        // Takes the env values as arguments rather than calling set_var: cargo
        // runs tests on parallel threads, and mutating process env from one of
        // them races every other test that reads it.
        let p = default_model_path(Some("/tmp/xdgdata".as_ref()), "/home/u".as_ref());
        assert_eq!(
            p,
            std::path::PathBuf::from("/tmp/xdgdata/parla/models/ggml-base.en.bin")
        );
    }

    #[test]
    fn model_path_falls_back_to_home_local_share() {
        let p = default_model_path(None, "/home/u".as_ref());
        assert_eq!(
            p,
            std::path::PathBuf::from("/home/u/.local/share/parla/models/ggml-base.en.bin")
        );
    }

    #[test]
    fn empty_xdg_data_home_falls_back_like_an_unset_one() {
        // Same rule as config::config_path_from — an exported-but-empty var is
        // unset per the XDG spec, and treating it as set yields a relative path.
        assert_eq!(
            default_model_path(Some("".as_ref()), "/home/u".as_ref()),
            default_model_path(None, "/home/u".as_ref())
        );
    }

    #[test]
    fn missing_model_at_default_path_suggests_fetching_it() {
        let path = model_path(&Config::default());
        assert!(missing_model_hint(&path).contains("parlad fetch-model"));
    }

    #[test]
    fn missing_model_at_custom_path_points_to_the_setting() {
        // whisper-rs already errors on a missing file, so the guard exists only
        // for the message: "Failed to create WhisperContext" leaves a user with
        // no idea *where* to put the model, and this is a daemon that refuses
        // to start. Asserting the path is what makes the guard load-bearing.
        // `.err()` rather than `.unwrap_err()`: the latter needs
        // `Transcriber: Debug`, which would mean deriving Debug on a live
        // whisper context just to write this assertion.
        let err = Transcriber::new(std::path::Path::new("/nonexistent/model.bin"), None)
            .err()
            .expect("a missing model must fail, not load")
            .to_string();
        assert!(err.contains("/nonexistent/model.bin"), "unhelpful error: {err}");
        assert!(err.contains("whisper_model"), "{err}");
        assert!(!err.contains("parlad fetch-model"));
    }

    #[test]
    fn prompt_joins_selected_terms_and_is_none_when_nothing_fits() {
        let words: Vec<String> = vec!["Parla".into(), "wlroots".into()];
        assert_eq!(prompt_from(&words, 223, str::len), Some("Parla, wlroots".to_string()));
        assert_eq!(prompt_from(&[], 223, str::len), None);
        assert_eq!(prompt_from(&words, 0, str::len), None);
        assert_eq!(prompt_from(&words, 223, |_| usize::MAX), None);
    }

    #[test]
    fn language_resolution_keeps_english_unless_a_usable_language_is_asked_for() {
        // English-only model: whatever was asked for.
        assert_eq!(resolve_language(false, Some("hi"), Some(17), 0), "en");
        assert_eq!(resolve_language(false, Some("auto"), None, 0), "en");
        assert_eq!(resolve_language(false, None, None, 0), "en");
        // Multilingual: omitted is today's English; auto is opt-in.
        assert_eq!(resolve_language(true, None, None, 100), "en");
        assert_eq!(resolve_language(true, Some("auto"), None, 100), "auto");
        assert_eq!(resolve_language(true, Some("hi"), Some(17), 100), "hi");
        // id 99 is the translate token on a 99-language (51865) vocabulary.
        assert_eq!(resolve_language(true, Some("yue"), Some(99), 99), "en");
        assert_eq!(resolve_language(true, Some("yue"), Some(99), 100), "yue");
        assert_eq!(resolve_language(true, Some("zz"), None, 100), "en");
    }

    #[test]
    fn thread_count_leaves_headroom_but_stays_inside_its_floor_and_ceiling() {
        assert_eq!(threads(16), 8); // 14 clamped down to the ceiling
        assert_eq!(threads(10), 8); // exactly at the ceiling
        assert_eq!(threads(9), 7); // inside the band, headroom applied
        assert_eq!(threads(6), 4); // exactly at the floor
        assert_eq!(threads(2), 4); // a dual-core still gets the floor
        assert_eq!(threads(0), 4); // and so does an unknown core count
    }

    #[test]
    fn segments_concatenate_with_no_separator_and_are_trimmed() {
        // Whisper pads each segment with its own leading space; inserting one
        // here would double it, and joining without the trim leaves the
        // transcript starting with whitespace.
        assert_eq!(
            assemble(&[" Hello there.".into(), " Second sentence.".into()]),
            "Hello there. Second sentence."
        );
    }

    #[test]
    fn a_transcript_of_nothing_but_markers_becomes_empty() {
        // Task 8 keys "Nothing heard" off the empty string, so this is the
        // guard that stops "[BLANK_AUDIO]" reaching the clipboard.
        assert_eq!(assemble(&[" [BLANK_AUDIO]".into()]), "");
        assert_eq!(assemble(&["  ".into()]), "");
        assert_eq!(assemble(&[]), "");
        // ...but a marker embedded in real speech is left alone.
        assert_eq!(assemble(&[" hello [MUSIC] world".into()]), "hello [MUSIC] world");
    }
}
