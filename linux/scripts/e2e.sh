#!/usr/bin/env bash
# Ubuntu, as a normal user. Needs bash, python3, dbus-daemon, sway,
# wl-clipboard, pipewire-bin, pipewire-pulse and wireplumber.
# Use whisper.cpp's samples/jfk.wav and an English whisper.cpp model.
set -euo pipefail
if (( $# != 4 )); then
    echo "usage: $0 PARLAD PARLACTL MODEL jfk.wav" >&2
    exit 2
fi
daemon=$(realpath -e "$1")
ctl=$(realpath -e "$2")
model=$(realpath -e "$3")
wav=$(realpath -e "$4")
umask 077
dir=$(mktemp -d /tmp/parla-e2e.XXXXXXXX)
log=$dir/parlad.log
failed=0
# CPU-only debug runs on a busy VM can exceed the manual 60-second wait.
transcription_secs=180

# All services stay in the foreground as direct children of this shell.
stop_jobs() {
    local pid
    for pid in "$@"; do kill "$pid" 2>/dev/null || :; done
    for pid in "$@"; do wait "$pid" 2>/dev/null || :; done
}
cleanup() {
    local code=$?
    trap - EXIT INT TERM HUP
    if (( code != 0 && !failed )); then cat "$dir"/*.log >&2 || :; fi
    local -a running
    mapfile -t running < <(jobs -pr)
    stop_jobs "${running[@]}"
    rm -rf -- "$dir"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

export HOME=$dir XDG_RUNTIME_DIR=$dir XDG_CONFIG_HOME=$dir/config
export XDG_STATE_HOME=$dir/state XDG_CACHE_HOME=$dir/cache XDG_DATA_HOME=$dir/data
export PIPEWIRE_RUNTIME_DIR=$dir PULSE_SERVER=unix:$dir/pulse/native
export DBUS_SESSION_BUS_ADDRESS=unix:path=$dir/bus
unset WAYLAND_DISPLAY WAYLAND_SOCKET DISPLAY SWAYSOCK PIPEWIRE_REMOTE PULSE_SOURCE PULSE_SINK
pw=$XDG_CONFIG_HOME/pipewire
wp=$XDG_CONFIG_HOME/wireplumber
mkdir -p "$XDG_CONFIG_HOME/parla" "$pw"/{pipewire,pipewire-pulse}.conf.d \
    "$wp"/{main.lua.d,wireplumber.conf.d}
# Disable hardware discovery on WirePlumber 0.4 and 0.5 respectively.
echo 'alsa_monitor.enabled = false' > "$wp/main.lua.d/89-no-alsa.lua"
echo 'wireplumber.profiles = { main = { monitor.alsa = disabled } }' > "$wp/wireplumber.conf.d/89-no-alsa.conf"

# Split at the pause after "my fellow Americans" so the two takes have
# different words. Both are played through the same monitor as the full WAV.
python3 - "$wav" "$dir" <<'PY'
import sys, wave
with wave.open(sys.argv[1]) as src:
    for name, frames in [('a', int(2.7 * src.getframerate())), ('b', src.getnframes())]:
        with wave.open(f'{sys.argv[2]}/{name}.wav', 'wb') as out:
            out.setparams(src.getparams())
            out.writeframes(src.readframes(frames))
PY

configure() {
    printf 'whisper_model = "%s"\noutput = "clipboard"\n[cleanup]\nprovider = "none"\n' \
        "$1" > "$XDG_CONFIG_HOME/parla/config.toml"
}
ln -s "$model" "$dir/model.bin"
configure "$dir/model.bin"

until_ready() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@" 2>/dev/null; do
        if (( SECONDS >= deadline )); then
            echo "Timed out waiting for $*" >&2
            return 1
        fi
        sleep .05
    done
}
display_ready() {
    local socket
    for socket in "$dir"/wayland-*; do
        if [[ -S $socket ]]; then
            export WAYLAND_DISPLAY=${socket##*/}
            return 0
        fi
    done
    return 1
}

dbus-daemon --session --nofork --address="$DBUS_SESSION_BUS_ADDRESS" >"$dir/bus.log" 2>&1 &
until_ready 10 test -S "$dir/bus"
case ${PARLA_COMPOSITOR:-sway} in
    sway)
        echo 'xwayland disable' > "$dir/sway.conf"
        WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
            sway -c "$dir/sway.conf" >"$dir/sway.log" 2>&1 &
        ;;
    kwin)
        KWIN_COMPOSE=Q LIBGL_ALWAYS_SOFTWARE=1 QT_QUICK_BACKEND=software \
            kwin_wayland --virtual --no-lockscreen --no-kactivities >"$dir/kwin.log" 2>&1 &
        ;;
    mutter)
        mutter --headless --wayland --no-x11 --virtual-monitor 1280x720 >"$dir/mutter.log" 2>&1 &
        ;;
    *) echo "PARLA_COMPOSITOR must be sway, kwin or mutter" >&2; exit 2 ;;
esac
until_ready 10 display_ready
# KWin can create the socket and then crash during renderer setup.
if [[ ${PARLA_COMPOSITOR:-sway} != sway ]]; then
    timeout 10 wayland-info >"$dir/wayland.log"
fi
if [[ ${PARLA_COMPOSITOR:-sway} == mutter ]]; then
    # Headless Mutter starts without a keyboard. wl-copy and wl-paste need
    # one to get focus. Keep the private session alive (python3-dbus).
    timeout 10 gdbus wait --session org.gnome.Mutter.RemoteDesktop
    python3 - >"$dir/keyboard.log" 2>&1 <<'PY' &
import dbus, signal
bus = dbus.SessionBus()
name = 'org.gnome.Mutter.RemoteDesktop'
desktop = dbus.Interface(bus.get_object(name, '/org/gnome/Mutter/RemoteDesktop'), name)
session = dbus.Interface(bus.get_object(name, desktop.CreateSession()), name + '.Session')
session.Start()
session.NotifyKeyboardKeysym(0xffe1, True)  # Shift creates the keyboard before any clients open.
session.NotifyKeyboardKeysym(0xffe1, False)
signal.pause()
PY
    keyboard_ready() { timeout 2 wayland-info | grep -E 'capabilities:.*keyboard' >/dev/null; }
    until_ready 10 keyboard_ready
fi

sink_ready() { timeout 2 pw-link -o | grep -F 'speech:monitor_FL' >/dev/null; }
mic_ready() {
    timeout 2 pw-link -l | grep -F '<- speech:monitor_FL' >/dev/null &&
        timeout 2 pw-metadata -n default | grep 'default.audio.source.*parla_mic' >/dev/null
}
audio() {
    local rate=$1
    echo "context.properties = { default.clock.rate = $rate default.clock.allowed-rates = [ $rate ] }" \
        > "$pw/pipewire.conf.d/clock.conf"
    echo "pulse.cmd = [ { cmd = \"load-module\" args = \"module-null-sink sink_name=speech rate=$rate channels=2\" } ]" \
        > "$pw/pipewire-pulse.conf.d/sink.conf"
    pipewire >"$dir/pipewire.log" 2>&1 & audio_jobs=($!)
    until_ready 10 test -S "$dir/pipewire-0"
    wireplumber >"$dir/wireplumber.log" 2>&1 & audio_jobs+=($!)
    pipewire-pulse >"$dir/pulse.log" 2>&1 & audio_jobs+=($!)
    until_ready 10 sink_ready
    microphone
}
microphone() {
    # cpal uses native PipeWire. Expose the monitor as its default Audio/Source.
    pw-loopback -C speech --capture-props='stream.capture.sink=true' \
        --playback-props='media.class=Audio/Source node.name=parla_mic' \
        >"$dir/monitor.log" 2>&1 & audio_jobs+=($!)
    until_ready 10 mic_ready
}

linked() { timeout 2 pw-link -l | grep -F "<- ${source_name:-parla_mic}:capture_FL" >/dev/null; }
unlinked() {
    local links
    links=$(timeout 2 pw-link -l) && [[ $links != *'<- parla_mic:capture_FL'* ]]
}
ready() {
    [[ $("$ctl" status) == Idle ]] || return 1
    [[ ${name:-} == on-demand ]] || { linked && grep -qF 'parlad: capturing' "$log"; }
}
boot() {
    env "$@" "$daemon" >"$log" 2>&1 & daemon_pid=$!
    if ! until_ready 30 ready; then
        timeout 2 pw-link -l >&2 || :
        cat "$log" >&2
        exit 1
    fi
    [[ ${name:-} == on-demand ]] || grep -F 'parlad: capturing' "$log"
}
expect() {
    local actual
    actual=$("$ctl" "$1") || return 1
    echo "$1 -> $actual"
    [[ $actual == "$2" ]]
}
play() {
    expect start recording && until_ready 5 linked && timeout 25 pw-play --target speech "$1" && sleep .25
}
read_clipboard() { timeout 2 wl-paste --no-newline; }
has_marker() { [[ $(read_clipboard) == unchanged ]]; }
marker() {
    if [[ ${PARLA_COMPOSITOR:-sway} == mutter ]]; then
        # Both helpers need focus. Let the writer claim the selection before reading.
        timeout 5 wl-copy unchanged >"$dir/copy.log" 2>&1 || return 1
    else
        wl-copy --foreground unchanged >"$dir/copy.log" 2>&1 &
    fi
    until_ready 5 has_marker
}
words() {
    local word
    for word in "${@:2}"; do
        [[ ${1,,} =~ (^|[^a-z])$word([^a-z]|$) ]] || return 1
    done
}
ms() { date +%s%3N; }
changed() {
    clip=$(read_clipboard) && [[ -n $clip && $clip != unchanged ]]
}
private_log() {
    # Only check after parlad has logged the outcome. A read error also fails.
    grep -Eiq 'fellow|americans|country' "$log" && return 1
    [[ $? == 1 ]]
}
dictate() {
    local clip start
    marker && play "$wav" || return 1
    start=$(ms)
    expect stop processing && until_ready "$transcription_secs" changed || return 1
    echo "stop to clipboard $(( $(ms) - start )) ms: $clip"
    # Default config: the words reach the clipboard and never the log.
    words "$clip" fellow americans country &&
        until_ready 5 grep -qF 'parlad: Parla — Copied' "$log" && private_log
}
cancel_recording() {
    marker && play "$dir/a.wav" && expect cancel cancelled && expect status Idle || return 1
    sleep 2
    unchanged && ! grep -q 'parlad: transcribing' "$log"
}
unchanged() {
    local actual
    actual=$(read_clipboard) || return 1
    echo "clipboard: $actual"
    [[ $actual == unchanged ]]
}
silence() {
    marker && expect start recording && sleep 2 && expect stop processing &&
        until_ready 10 grep -F 'parlad: Parla — Nothing heard' "$log" && unchanged
}
status() {
    local refusal
    refusal=$("$ctl" allow-paste 2>&1) && return 1
    [[ $refusal == *'set output = "paste"'* ]] || return 1
    expect status Idle && expect stop ignored && expect start recording &&
        expect status Recording && expect cancel cancelled && expect status Idle
}
two_copies() { [[ $(grep -c 'parlad: Parla — Copied' "$log") == 2 ]]; }
# "country" only: this case checks which audio the second take got, not how
# well a tiny model hears it under load.
second_ready() { clip=$(read_clipboard) && words "$clip" country; }
second_dictation() {
    local clip
    play "$dir/a.wav" && expect stop processing &&
        play "$dir/b.wav" && expect stop processing &&
        until_ready "$((2 * transcription_secs))" two_copies && until_ready 5 second_ready || return 1
    echo "second clipboard: $clip"
    [[ ! ${clip,,} =~ fellow|american ]] && private_log
}
no_model() {
    local result=0
    configure "$dir/missing.bin"
    timeout 10 "$daemon" >"$log" 2>&1 || result=$?
    configure "$dir/model.bin"
    echo "exit $result"
    (( result > 0 && result < 124 )) && grep -F "$dir/missing.bin" "$log"
}
no_compositor() {
    play "$wav" && expect stop processing &&
        until_ready "$transcription_secs" grep -F 'parlad: Parla — clipboard failed' "$log" &&
        kill -0 "$daemon_pid" && expect status Idle || return 1
    # With no clipboard and no log, the words survive in a private file.
    local kept=$XDG_RUNTIME_DIR/parla/last-dictation.txt
    [[ $(stat -c %a "$kept") == 600 ]] && words "$(cat "$kept")" fellow americans country && private_log
}
report() {
    local verdict=$1
    if [[ $verdict == FAIL ]]; then
        failed=1
        cat "$log" >&2
    fi
    echo "$verdict $name ($(( $(ms) - began )) ms)"
}
run() {
    local name=$1 began verdict=PASS
    shift
    if [[ $name != no-model ]]; then boot "$@"; fi
    began=$(ms)
    "${name//-/_}" || verdict=FAIL
    report "$verdict"
    if [[ $name != no-model ]]; then finish; fi
}
finish() {
    grep -E 'parlad: (transcribing|notify failed|Parla — )' "$log" || :
    stop_jobs "$daemon_pid"
}

audio 48000
run dictate
run cancel-recording
run silence
run status
run second-dictation
run no-model
run no-compositor -u WAYLAND_DISPLAY

name=device-rate
began=$(ms)
verdict=PASS
for rate in 44100 48000; do
    stop_jobs "${audio_jobs[@]}"
    audio "$rate"
    boot
    grep -qF "parlad: capturing $rate Hz," "$log" && dictate || verdict=FAIL
    finish
done
report "$verdict"
reopened() { ready && [[ $(grep -c 'parlad: capturing' "$log") == 2 ]]; }
mic_replug() {
    dictate || return 1
    stop_jobs "${audio_jobs[-1]}"
    unset 'audio_jobs[-1]'
    until_ready 10 grep -F 'parlad: microphone disconnected' "$log" || return 1
    microphone || return 1
    until_ready 20 reopened && kill -0 "$daemon_pid" && dictate
}
on_demand() {
    unlinked && dictate && until_ready 5 unlinked
}
# A silent selected source, with the normal speech source available as a
# fallback. Reuse the same node name after unplugging, before the next poll.
headset() {
    pw-loopback "$@" --playback-props='media.class=Audio/Source node.name=headset node.nick=Jabra priority.session=1' \
        >"$dir/headset.log" 2>&1 & pin_pid=$!
    until_ready 5 headset_ready
}
headset_ready() { timeout 2 pw-link -o | grep -F 'headset:capture_FL' >/dev/null; }
pinned_replug() {
    local player links
    marker && expect start recording || return 1
    stop_jobs "$pin_pid"
    timeout 10 pw-play --target speech "$dir/a.wav" & player=$!
    sleep .3
    links=$(timeout 2 pw-link -l) || return 1
    sleep .8
    headset -C speech --capture-props='stream.capture.sink=true' || return 1
    wait "$player" && [[ $links != *'<- parla_mic:capture_FL'* ]] &&
        until_ready 10 reopened && expect stop ignored && unchanged &&
        ! grep -q 'parlad: transcribing' "$log" && dictate
}
run mic-replug
headset --capture-props='node.autoconnect=false'
sed -i '1i input_device = "jabra"' "$XDG_CONFIG_HOME/parla/config.toml"
source_name=headset run pinned-replug
stop_jobs "$pin_pid"
configure "$dir/model.bin"
sed -i '1i microphone = "on-demand"' "$XDG_CONFIG_HOME/parla/config.toml"
run on-demand
# Only in the isolated Mutter session. Give D-Bus activated desktop services
# the same display and environment as the test clients.
paste() {
    local grant interfaces refusal
    export XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_TYPE=wayland GDK_BACKEND=wayland GSK_RENDERER=cairo LANG=C.UTF-8
    dbus-update-activation-environment --all || return 1
    interfaces=$(timeout 15 gdbus introspect --session --dest org.freedesktop.portal.Desktop \
        --object-path /org/freedesktop/portal/desktop) || return 1
    grep -F 'interface org.freedesktop.portal.RemoteDesktop' <<<"$interfaces" || return 1
    # Ubuntu 24.04 has paste support but no global shortcuts on GNOME.
    if [[ $interfaces != *org.freedesktop.portal.GlobalShortcuts* ]]; then
        refusal=$(timeout 10 "$ctl" bind-key 2>&1) && return 1
        echo "$refusal"
        [[ $refusal == *'parlactl toggle'* && $refusal != *$'\n'* && ! -e $XDG_STATE_HOME/parla/hold-to-talk ]] || return 1
    fi
    timeout 15 "$ctl" allow-paste & grant=$!
    # GNOME 46 defaults to Remember. Alt+I enables interaction, Alt+S shares.
    python3 - <<'PYTHON' || return 1
import dbus, time
bus = dbus.SessionBus()
name = 'org.gnome.Mutter.RemoteDesktop'
desktop = dbus.Interface(bus.get_object(name, '/org/gnome/Mutter/RemoteDesktop'), name)
keyboard = dbus.Interface(bus.get_object(name, desktop.CreateSession()), name + '.Session')
keyboard.Start()
time.sleep(2)
for key in (23, 31):
    for code, down in [(56, True), (key, True), (key, False), (56, False)]:
        keyboard.NotifyKeyboardKeycode(code, down)
    time.sleep(.5)
keyboard.Stop()
PYTHON
    wait "$grant" || return 1
    [[ $(stat -c %a "$XDG_STATE_HOME/parla/paste-token") == 600 ]] || return 1
    expect allow-paste "Paste already enabled" || return 1
    # Dictate after a restart, without interacting with a second dialog.
    finish
    boot
    python3 - "$dir" <<'PYTHON' &
import gi, sys
from pathlib import Path
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk
root = Path(sys.argv[1])
window = Gtk.Window()
entry = Gtk.Entry()
window.add(entry)
entry.connect('focus-in-event', lambda *_: (root / 'focused').touch())
entry.connect('changed', lambda e: (root / 'entry').write_text(e.get_text()))
window.show_all()
entry.grab_focus()
Gtk.main()
PYTHON
    until_ready 10 test -e "$dir/focused" && play "$wav" && expect stop processing &&
        until_ready "$transcription_secs" grep -F 'parlad: Parla — ' "$log" &&
        grep -qF 'parlad: Parla — Pasted' "$log" &&
        until_ready 5 test -s "$dir/entry" && read_clipboard > "$dir/expected" &&
        words "$(cat "$dir/expected")" fellow americans country &&
        cmp "$dir/expected" "$dir/entry" && private_log
}
if [[ ${PARLA_COMPOSITOR:-sway} == mutter ]]; then
    configure "$dir/model.bin"
    sed -i 's/output = "clipboard"/output = "paste"/' "$XDG_CONFIG_HOME/parla/config.toml"
    run paste
fi
exit "$failed"
