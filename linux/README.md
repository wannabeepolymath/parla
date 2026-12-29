# Parla for Linux

Push-to-talk dictation for sway, Hyprland and river. Hold a key, speak, release —
Parla transcribes your speech on-device with whisper.cpp, optionally cleans it
up with an LLM, and copies the result for you to paste.

GNOME and KDE support hold-to-talk on recent versions, toggle recording and
optional paste at the cursor.
On wlroots desktops you can also type into the focused window with `wtype`.

## Install

The CI package targets Ubuntu 24.04 on x86-64. Download the `parla-linux`
artifact from a successful Linux CI run, unzip it and install the package
from the extracted directory.

    sudo apt install ./parla_*.deb

This installs `parlad`, `parlactl` and a systemd user service. The service stays
off until you enable it. Run `parlad fetch-model` as your regular user, then
follow **Hotkey** to set up push-to-talk.

## Build

whisper.cpp is compiled from source and its bindings are generated at build
time, so this needs cmake, a C/C++ toolchain, libclang, and the development
headers for your audio stack — ALSA, plus PipeWire and PulseAudio. That is what
the build links against, derived from the crates rather than from an install
anyone has run here, so expect to translate it into your distro's package names.

    cd linux && cargo build --release

By default, a source build tunes whisper.cpp for the CPU of the machine that builds it.

Binaries land in `linux/target/release/{parlad,parlactl}`. Put both somewhere on
your PATH — your compositor spawns `parlactl` by name, and it inherits the PATH
the compositor itself was started with (a display manager's PATH is often
minimal, so `~/.local/bin` may not be on it):

    install -Dm755 target/release/parlad target/release/parlactl -t ~/.local/bin/

## Model

Download the default English model (`base.en`) before starting the daemon:

    parlad fetch-model

This saves `ggml-base.en.bin` in `$XDG_DATA_HOME/parla/models` (by default,
`~/.local/share/parla/models`). Running the command again keeps the existing file.

For a different model, pass its name, for example:

    parlad fetch-model small

Choose `tiny.en`, `base.en`, `small.en` or `medium.en` for English only, or
`tiny`, `base`, `small`, `medium` or `large-v3-turbo` for multilingual use.
Copy the printed `whisper_model` line to the top of your config and restart
`parlad`. See **Language** to select a language other than English.

To download the default model manually with curl instead:

    models="${XDG_DATA_HOME:-$HOME/.local/share}/parla/models"
    mkdir -p "$models"
    curl -fL -o "$models/ggml-base.en.bin" \
      https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin

## Configure

`~/.config/parla/config.toml` — every key is optional and falls back to a
default, and a malformed file degrades to stock behaviour with a complaint on
stderr rather than refusing to start.

    dictionary = ["Kubernetes", "wlroots"]   # names whisper keeps mangling
    watchdog_secs = 30                       # see "If a recording never stops"
    microphone = "always"                    # or "on-demand"
    recording_notice = true
    # input_device = "jabra"                 # omit for the system default
    log_transcripts = false                  # keep dictated text out of the journal
    # whisper_model = "/path/to/ggml-medium.en.bin"
    # language = "auto"                     # see "Language"

Parla shows “Recording” during a take and “Processing” until the result is ready.
Set `recording_notice = false` to keep only the usual outcome notifications.

The default keeps the microphone open so you can speak as soon as you press
the key. With `microphone = "on-demand"`, Parla opens it on press and releases
it on stop, cancellation or timeout. The first samples took about 17 ms to
arrive in our Linux VM (median of seven opens, 14–19 ms). You can lose that
much of the first word. Physical and Bluetooth microphones may take longer.
If your compositor starts `parlad`, wait for the PipeWire socket first because
Parla checks for it only once, when it first tries to open the microphone.

Run `parlad list-devices` to see input names. `input_device` selects the first
name containing the text, ignoring case. If the input is unavailable, Parla
refuses to record and keeps looking about every two seconds in always-on mode.
On-demand mode tries again on your next press. A disconnect discards any
recording in progress and sends a notification.

On native PipeWire, Parla protects a selected microphone against switching
inputs after a brief disconnect. If `PIPEWIRE_PROPS` is nonempty, Parla leaves
it unchanged. Include `node.dont-reconnect=true node.dont-fallback=true node.dont-move=true`
in that variable to keep this protection. On other audio backends, a brief disconnect may
let the system switch microphones before Parla detects it. Leave `input_device`
unset to follow the system default. The aliases `input_default` and
`sink_default` also use the default input and print a warning.

Cleanup is off by default. To enable Anthropic, add this table and export
`ANTHROPIC_API_KEY` in the session that starts `parlad`. Only Anthropic uses
that variable by default.

    [cleanup]
    provider = "anthropic"

For Groq or any OpenAI-compatible endpoint:

    [cleanup]
    provider = "openai-compatible"
    base_url = "https://api.groq.com/openai/v1"
    model = "openai/gpt-oss-120b"
    api_key_env = "GROQ_API_KEY"

Spoken shorthand is expanded by the same cleanup pass, so it needs a provider:

    [snippets]
    "my work email" = "daksh@example.com"

Set `provider = "none"` or omit `provider` to get the raw transcript.
Cleanup failing is never fatal: if the LLM errors out or the key is missing, the
raw transcript goes to the clipboard and the notification says so.

`api_key_env` names an environment variable — the key is read from `parlad`'s
own environment, so it has to be exported in the session that starts the daemon.
An inline `api_key` works too, at the cost of putting the key in a file.

## Privacy

Transcription always runs on-device. Cleanup stays off until you choose a
provider. With cleanup enabled, Parla sends each transcript, your dictionary
and all snippet triggers and expansions to that provider. At startup,
`parlad` reports the destination host or says cleanup is off.

By default, stderr and the systemd journal show the outcome and character
count. Notifications still show a preview. Set `log_transcripts = true` above
all tables to log the preview too, or the **full text** if copying fails.
Clipboard managers can keep a history of everything you copy.

If copying fails, Parla shows the full text until dismissed. With logging
off, it also replaces `$XDG_RUNTIME_DIR/parla/last-dictation.txt` with a
private copy. If the runtime directory is unavailable, the notification
is the only copy. A successful copy leaves the recovery file alone.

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
- `output = "paste"` on GNOME and KDE copies a single line, then sends
  Ctrl+V to the focused window. It replaces control characters just like
  typing and keeps the text on the clipboard. Keep the target field focused.
  For terminals, set `paste_keys = "ctrl+shift+v"` instead of the default
  `"ctrl+v"`. This setting applies to every window.
- `output = "type"` uses `wtype` on the daemon's PATH and your
  compositor's Wayland virtual keyboard protocol. Keep the target field
  focused until typing finishes. Parla replaces runs of control characters
  (including line breaks and tabs) with a space so typing won't submit a
  form, switch fields or erase text mid-dictation.
  Speed depends on the compositor and tops out around 250 characters per
  second with `wtype` 0.4. A long dictation can take several seconds to appear.

After enabling paste and restarting `parlad`, run `parlactl allow-paste`.
If the Remote Desktop dialog appears, allow keyboard control and choose
to remember the selection. Parla requests no screen or clipboard access
through the portal. The desktop may ask again at login if you revoked
permission. While waiting for access or after a refusal, Parla copies the
original text for you to paste. Run `parlactl allow-paste` to try again.
If the shortcut fails, check the field before pasting manually.
Copying something else after Parla checks the clipboard or during GNOME's
250 ms focus delay can paste that new content instead.

Typing is opt-in because text can arrive late, incomplete or with repeated
characters even when `wtype` reports success. In a headless sway VM, the
unmodified `wtype -` command dropped the first character in 3 of 50 terminal
runs. Parla waits 20 ms before typing. Under heavy load, one of 100 runs with
that delay delivered the end of a sentence late and another added 16 spaces.
Even with a 100 ms delay, one sentence hadn't appeared 150 ms after `wtype`
exited. Copying avoids these keystroke errors.

If `wtype` is missing, fails or times out, Parla copies the entire dictation
with its original line breaks and tells you why. Check for any text already
typed before pasting. On GNOME and KDE, use clipboard or paste mode. Their Wayland
compositors lack the virtual keyboard protocol that `wtype` needs.

Parla normally serves the clipboard itself, including on sway and KDE.
On GNOME and other compositors without Wayland data-control, install
`wl-clipboard` so Parla can send the text to `wl-copy` over stdin. This can
briefly move focus away from your editor. Parla waits 250 ms for focus to
return before sending the paste shortcut. A slow desktop can still miss it.
The helper can keep serving the text after Parla exits. If it fails or takes
over five seconds to start serving, check the notification for your recovery copy.

## Hotkey

    parlactl setup

This prints instructions without changing your settings. It works even if
`parlad` is stopped.

**Hold to talk on GNOME 48+ and KDE Plasma 6.1+** requires xdg-desktop-portal
1.19.4 or newer. If you built from source, also install the desktop entry with
`install -Dm644 dist/io.github.wannabeepolymath.parla.desktop -t ~/.local/share/applications/`
from the Linux workspace. The package installs it for you.

With `parlad` running, run `parlactl bind-key` and approve the shortcut if
prompted. Hold the key it prints (suggested key **F9**) while speaking and
release to transcribe. Change the key in **Settings > Apps > Parla > Global
Shortcuts** on GNOME (opening Parla from the app grid takes you there) or in
**System Settings > Shortcuts** on KDE. The new key works immediately; changing
or clearing it during a hold discards that recording. Parla restores the key at
startup unless you cleared it while `parlad` was running. If restoring fails, or
to turn it back on after a restart, run `parlactl bind-key` again.
On Plasma before 6.8, releasing another key during a hold can end the recording
early. Use toggle mode if this affects you or the shortcut service is unavailable.

**Toggle on GNOME and KDE Plasma on Wayland:** Run the printed commands in a terminal.
The shortcut runs `parlactl toggle`. Press Super+Shift+T once to start, speak,
press it again to stop, then paste unless automatic paste is on. Choose a
different combination if that one is taken. On KDE, sign out and back in to
load the shortcut.

**sway, Hyprland and river-classic:** Paste the printed snippet into your config
(`~/.config/sway/config`, `~/.config/hypr/hyprland.conf`,
`~/.config/river/init`) and reload the compositor — `swaymsg reload`,
`hyprctl reload`, or re-running `~/.config/river/init`.

The default hotkey is **Right Ctrl, held down**. Hold it for as long as you are
speaking and release when you are done — a tap does nothing useful, because it
records for the few milliseconds the key was down.

Right Ctrl rather than Right Alt on purpose: on AltGr layouts Right Alt *is*
AltGr, and binding it away breaks typing `@ € { } \` and every accented
character.

This uses your compositor's own keybinding system, so Parla needs **no special
permissions** — no `input` group, no udev rule, no root.

On desktops without release bindings, including niri and river ≥0.4,
one ordinary shortcut running `parlactl toggle` is sufficient for toggle mode.

## Run

    parlad

It logs to stderr and must run inside your Wayland session — it needs
`WAYLAND_DISPLAY` for typing and clipboard access. A notification daemon
(mako, dunst, …) shows whether Parla typed, pasted or copied your words.
Without one, dictation still works, but you won't see the fallback warning.
Focus a text field, hold your hotkey, speak and release. Paste if Parla
copied the result.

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

## Run at login

After installing the package and downloading the model, stop any copy of
`parlad` you started in a terminal. Enable the service from your Wayland session.

    systemctl --user enable --now parlad

Your compositor needs to start `graphical-session.target` at login and pass
`WAYLAND_DISPLAY` to the systemd user manager. If
`systemctl --user show-environment | grep '^WAYLAND_DISPLAY='` prints nothing,
run `systemctl --user import-environment WAYLAND_DISPLAY` from the compositor's
startup config before starting the service.

For cloud cleanup, put the variable named by `api_key_env` in a private file
such as `~/.config/parla/cleanup.env` (mode `600`), one line like
`ANTHROPIC_API_KEY=your-key`. Run `systemctl --user edit parlad` and add the
following lines above the editor's cut-off line.

    [Service]
    EnvironmentFile=%h/.config/parla/cleanup.env

Run `systemctl --user restart parlad` to pick up the key.

## If a recording never stops

sway [#6456](https://github.com/swaywm/sway/issues/6456): pressing another key
while the hotkey is held can make sway drop the release edge, so the `stop`
never arrives. `watchdog_secs` bounds that — the recording self-cancels and
notifies rather than capturing until the disk fills. Raise it if you dictate in
long stretches — up to 300 seconds, the length of the capture buffer. Anything
higher is clamped to that (and says so on stderr), because a recording that
outlives the buffer loses its opening words.

The capture buffer holds `watchdog_secs` plus one second of mono audio at the
microphone's own rate (logged on each open with its size): about 6 MB at 48 kHz
with the default 30 s, about 58 MB at 300 s. Each recording is resampled to
16 kHz once, after you release the key.

## Known limitations in M1

- Holding a modifier while Parla types can trigger shortcuts. With the default
  hold-to-talk binding, Right Ctrl is already up when typing starts.
- No password-field protection. Parla cannot tell if the focused field is a
  password prompt and can type or paste into it. Don't dictate secrets.
- Parla reads the input format each time it opens the microphone. A rate
  change that leaves the stream running may go unnoticed until it reopens.
- No pill overlay and no live partial transcript; notifications are the only
  feedback while it works.
- If you opt into cleanup, the provider receives your dictionary and all
  snippets even when you don't say any of those words.
