# Parla for Linux (wlroots)

Push-to-talk dictation for sway, Hyprland and river. Hold a key, speak, release —
Parla transcribes your speech on-device with whisper.cpp, optionally cleans it
up with an LLM, and copies the result for you to paste.

**Milestone 1** also supports optional typing into the focused window with
`wtype` and clipboard fallback.

## Build

whisper.cpp is compiled from source and its bindings are generated at build
time, so this needs cmake, a C/C++ toolchain, libclang, and the development
headers for your audio stack — ALSA, plus PipeWire and PulseAudio. That is what
the build links against, derived from the crates rather than from an install
anyone has run here, so expect to translate it into your distro's package names.

    cd linux && cargo build --release

Binaries land in `linux/target/release/{parlad,parlactl}`. Put both somewhere on
your PATH — your compositor spawns `parlactl` by name, and it inherits the PATH
the compositor itself was started with (a display manager's PATH is often
minimal, so `~/.local/bin` may not be on it):

    install -Dm755 target/release/parlad target/release/parlactl -t ~/.local/bin/

## Model

    mkdir -p ~/.local/share/parla/models
    curl -L -o ~/.local/share/parla/models/ggml-base.en.bin \
      https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin

That path is the default. Point `whisper_model` at another file to use a
different one.

## Configure

`~/.config/parla/config.toml` — every key is optional and falls back to a
default, and a malformed file degrades to stock behaviour with a complaint on
stderr rather than refusing to start.

    dictionary = ["Kubernetes", "wlroots"]   # names whisper keeps mangling
    watchdog_secs = 30                       # see "If a recording never stops"
    # whisper_model = "/path/to/ggml-medium.en.bin"
    # language = "auto"                     # see "Language"

    [cleanup]
    provider = "anthropic"          # or "openai-compatible", or "none"
    model = "claude-sonnet-5"
    api_key_env = "ANTHROPIC_API_KEY"

For Groq or any OpenAI-compatible endpoint:

    [cleanup]
    provider = "openai-compatible"
    base_url = "https://api.groq.com/openai/v1"
    model = "openai/gpt-oss-120b"
    api_key_env = "GROQ_API_KEY"

Spoken shorthand is expanded by the same cleanup pass, so it needs a provider:

    [snippets]
    "my work email" = "daksh@example.com"

Set `provider = "none"` to skip cleanup entirely and get the raw transcript.
Cleanup failing is never fatal: if the LLM errors out or the key is missing, the
raw transcript goes to the clipboard and the notification says so.

`api_key_env` names an environment variable — the key is read from `parlad`'s
own environment, so it has to be exported in the session that starts the daemon.
An inline `api_key` works too, at the cost of putting the key in a file.

## Language

Omitted, `language` is `"en"`: every model decodes as English, so a
multilingual custom model (one without `.en` in its name) still produces English
until you set it. `language = "auto"` detects the spoken language on each
dictation, at the cost of one extra encoder pass. A whisper code such as
`"hi"` pins that language. An English-only model always decodes as English,
and a code the model does not know falls back to English; both say so on
stderr at startup.

Known limit of `"auto"`: whisper.cpp 1.8.3's own detection scans its global
language list, so on an older 51865-vocabulary multilingual model it also
considers one token that is not a language.

## Output

Set `output` at the top of `~/.config/parla/config.toml`, before any section
headers. Restart `parlad` after making changes.

- `output = "clipboard"` (default) preserves paragraph breaks. Paste the text
  yourself. Copying replaces the previous clipboard contents.
- `output = "type"` uses `wtype` on the daemon's PATH and your
  compositor's Wayland virtual keyboard protocol. Keep the target field
  focused until typing finishes. Parla replaces line breaks with spaces so
  Enter won't send a message or submit a form mid-dictation.
  Speed depends on the compositor and tops out around 250 characters per
  second with `wtype` 0.4. A long dictation can take several seconds to appear.

Typing is opt-in because text can arrive late, incomplete or with repeated
characters even when `wtype` reports success. In a headless sway VM, the
unmodified `wtype -` command dropped the first character in 3 of 50 terminal
runs. Parla waits 20 ms before typing. Under heavy load, one of 100 runs with
that delay delivered the end of a sentence late and another added 16 spaces.
Even with a 100 ms delay, one sentence hadn't appeared 150 ms after `wtype`
exited. Copying avoids these keystroke errors.

If `wtype` is missing, fails or times out, Parla copies the entire dictation
with its original line breaks and tells you why. Check for any text already
typed before pasting. GNOME and KDE lack the required typing protocol and
fall back to the clipboard today.

## Hotkey

    parlactl setup

This prints a config snippet. **Paste it into your own compositor config**
(`~/.config/sway/config`, `~/.config/hypr/hyprland.conf`,
`~/.config/river/init`) and reload the compositor — `swaymsg reload`,
`hyprctl reload`, or re-running `~/.config/river/init`. `parlactl setup` does
not edit anything for you, and it works whether or not `parlad` is running.

The default hotkey is **Right Ctrl, held down**. Hold it for as long as you are
speaking and release when you are done — a tap does nothing useful, because it
records for the few milliseconds the key was down.

Right Ctrl rather than Right Alt on purpose: on AltGr layouts Right Alt *is*
AltGr, and binding it away breaks typing `@ € { } \` and every accented
character.

This uses your compositor's own keybinding system, so Parla needs **no special
permissions** — no `input` group, no udev rule, no root.

niri and river ≥0.4 cannot express a key-release binding at all and need the
evdev backend, which is not in this milestone. `parlactl setup` says so instead
of printing a snippet that would silently do nothing.

## Run

    parlad

It logs to stderr and must run inside your Wayland session — it needs
`WAYLAND_DISPLAY` for typing and clipboard access. A notification daemon
(mako, dunst, …) shows whether Parla typed or copied your words. Without one,
dictation still works, but you won't see the fallback warning. Focus a text
field, hold your hotkey, speak and release. Paste if Parla copied the result.

Dictations are transcribed one at a time, in the order you released the key,
so one finishes typing or copying before the next starts. `parlactl cancel` while
recording discards only that recording. `parlactl cancel` with nothing
recording revokes every dictation still being transcribed. None of them
is typed or copied, each shows "Cancelled — nothing copied", and the reply
is `cancelled` (or `ignored` when nothing was pending, or the only one is
already being typed or copied). So a dictation still
in progress after a cancelled recording needs a second cancel.

`parlactl status` reports what the daemon is doing; `parlactl start` and
`parlactl stop` are the same commands the keybinding runs, useful for testing
without a hotkey.

## If a recording never stops

sway [#6456](https://github.com/swaywm/sway/issues/6456): pressing another key
while the hotkey is held can make sway drop the release edge, so the `stop`
never arrives. `watchdog_secs` bounds that — the recording self-cancels and
notifies rather than capturing until the disk fills. Raise it if you dictate in
long stretches — up to 300 seconds, the length of the capture buffer. Anything
higher is clamped to that (and says so on stderr), because a recording that
outlives the buffer loses its opening words.

The capture buffer holds `watchdog_secs` plus one second of mono audio at the
microphone's own rate (logged at startup with its size): about 6 MB at 48 kHz
with the default 30 s, about 58 MB at 300 s. Each recording is resampled to
16 kHz once, after you release the key.

## Known limitations in M1

- Holding a modifier while Parla types can trigger shortcuts. With the default
  hold-to-talk binding, Right Ctrl is already up when typing starts.
- No password-field protection. Parla cannot tell if the focused field is a
  password prompt and can type into it. Don't dictate secrets.
- The microphone is opened once, at startup, with its default format. A device
  that changes rate or is unplugged afterwards is not followed; restart
  `parlad`.
- No pill overlay and no live partial transcript; notifications are the only
  feedback while it works.
- Unless `provider = "none"`, the transcript is sent to whichever LLM endpoint
  you configured. Transcription itself is always on-device.
