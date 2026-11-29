#!/bin/sh
# Host check for bench-device.sh with a fake adb and cmake: local file names never reach the device shell, and
# relative model paths still resolve after the script changes into the clips directory. usage: bench-device-test.sh
set -eu
src=$(cd "$(dirname "$0")" && pwd)/bench-device.sh
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/android/scripts" "$t/sdk/cmake/3.22.1/bin" "$t/bin" "$t/clips dir" "$t/work/models"
cp "$src" "$t/android/scripts/"
b=$t/android/app/build/device-bench/build; lib=$t/sdk/ndk/27.1.12297006/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/lib/aarch64-linux-android
mkdir -p "$b" "$lib"; : > "$b/CMakeCache.txt"; : > "$b/parla-bench"; : > "$b/libwhisper.so"; : > "$lib/libc++_shared.so"
printf '#!/bin/sh\nexit 0\n' > "$t/sdk/cmake/3.22.1/bin/cmake"
cat > "$t/bin/adb" <<'EOF'
#!/bin/sh
# push: every local source must exist; shell: record the command string the device would run.
case $1 in
  push) shift; [ "$1" = --sync ] && shift; while [ $# -gt 1 ]; do [ -e "$1" ] || { echo "adb: missing $1" >&2; exit 1; }
        case $1 in *libwhisper.so) [ -z "${ADB_FAIL_LIB:-}" ] || { echo "adb: push failed" >&2; exit 1; } ;; esac; shift; done ;;
  shell) printf '%s\n' "$2" >> "$ADB_LOG" ;;
esac
EOF
chmod +x "$t/sdk/cmake/3.22.1/bin/cmake" "$t/bin/adb"
evil='base;cd ..;touch outside;#'
: > "$t/clips dir/p1 $evil.wav"; echo text > "$t/clips dir/p1 $evil.txt"; : > "$t/clips dir/p2.wav"
: > "$t/work/models/$evil.bin"
cd "$t/work"  # relative model path, resolved by the script before it changes directory
ADB_LOG="$t/adb.log" ANDROID_HOME="$t/sdk" PATH="$t/bin:$PATH" COOL=0 CLIPS='p*.wav' THREADS=4 CTX=0 COLD=0 \
  sh "$t/android/scripts/bench-device.sh" "$t/clips dir" "models/$evil.bin" > "$t/out.txt"
! grep -F -e ';cd' -e 'touch' -e 'clips dir' -e "$evil" "$t/adb.log" || { echo "FAIL: a local name reached adb shell" >&2; exit 1; }
grep -q 'models/m1.bin  *clips/c1.wav=clips/c1.txt clips/c2.wav$' "$t/adb.log" || { echo "FAIL: unexpected bench command" >&2; cat "$t/adb.log" >&2; exit 1; }
grep -qF "$evil.wav" "$t/android/app/build/device-bench/results/names.tsv"
# A failed library push stops the run before any benchmark (no results from stale device libraries).
: > "$t/adb.log"
if ADB_FAIL_LIB=1 ADB_LOG="$t/adb.log" ANDROID_HOME="$t/sdk" PATH="$t/bin:$PATH" COOL=0 CLIPS='p*.wav' THREADS=4 CTX=0 COLD=0 \
  sh "$t/android/scripts/bench-device.sh" "$t/clips dir" "models/$evil.bin" > "$t/out2.txt" 2>&1; then
  echo "FAIL: bench continued after a failed library push" >&2; exit 1
fi
! grep -q 'parla-bench ' "$t/adb.log" || { echo "FAIL: benchmark ran after a failed push" >&2; exit 1; }
echo "bench-device-test: PASS"
