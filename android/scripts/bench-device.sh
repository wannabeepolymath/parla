#!/bin/sh
# On-device recognition benchmark. Builds parla-bench (android/native/bench.cpp) with the app's pinned NDK and
# CMake, exactly the app's native libraries (all ggml CPU variants, c++_shared), pushes it with the model(s) and
# clips to /data/local/tmp/parla-bench and runs a threads x audio_ctx x trim matrix through `adb shell`.
# No root, no app data, nothing installed. Prints a summary table; raw rows stay in app/build/device-bench/results.
#
# usage: bench-device.sh clips-dir model.bin [model.bin ...]
#   clips-dir: WAVs (16 kHz mono s16le) with optional same-name .txt expected text (scripts/bench-clips.sh output)
# env: THREADS="4 6 8"  CTX="0 app"  (0 = full 30 s window with the stage split; app = the shipped lifecycle:
#      resident weights, fresh state per call, bridge_policy window_for, no stage split; auto = audio_ctx_for; or N)
#      TRIM="0"  (1 = bridge_policy speech_span)  RUNS=3 (resident; min is reported)  COLD=1 (one cold load row)
#      CLIPS="w-*.wav p*.wav q*-32-*.wav long*.wav"  COOL=15 (seconds between configs, against thermal carry-over)
#      ANDROID_SERIAL (adb's own)  KEEP=0 (1 keeps /data/local/tmp/parla-bench)
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 2 ] || { sed -n '2,13p' "$0"; exit 2; }
clips=$(cd "$1" && pwd); shift
for model; do set -- "$@" "$(cd "$(dirname "$model")" && pwd)/$(basename "$model")"; shift; done  # absolute before any cd
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
ndk=$sdk/ndk/27.1.12297006; cmake=$sdk/cmake/3.22.1/bin/cmake
out=$here/app/build/device-bench; dev=/data/local/tmp/parla-bench
THREADS=${THREADS:-"4 6 8"}; CTX=${CTX:-"0 app"}; TRIM=${TRIM:-0}; RUNS=${RUNS:-3}; COLD=${COLD:-1}
CLIPS=${CLIPS:-"w-*.wav p*.wav q*-32-*.wav long*.wav"}; COOL=${COOL:-15}

if [ ! -f "$out/build/CMakeCache.txt" ]; then
  "$cmake" -S "$here/native" -B "$out/build" -G Ninja -DCMAKE_MAKE_PROGRAM="$sdk/cmake/3.22.1/bin/ninja" \
    -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-33 \
    -DANDROID_STL=c++_shared -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON -DCMAKE_BUILD_TYPE=Release -DPARLA_BENCH=ON >/dev/null
fi
"$cmake" --build "$out/build" -j 8 >/dev/null  # incremental: always the current sources

adb shell "mkdir -p $dev/models $dev/clips"
adb push --sync "$out/build/parla-bench" "$ndk/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" "$dev/" >/dev/null
# -exec keeps each library path one argument, spaces included; with + a failed push fails find, and set -e stops here.
find "$out/build" \( -name 'libggml*.so' -o -name libwhisper.so \) -exec sh -c 'adb push --sync "$@" "$0"' "$dev/" {} + >/dev/null
# Local names never reach the device shell: every file is pushed to a fixed name (c<N>.wav, m<N>.bin) and
# results/names.tsv maps them back.
rm -rf "$out/results"; mkdir -p "$out/results"
names=""; k=0
cd "$clips"
for w in $CLIPS; do  # one loop: glob results are never split again
  [ -f "$w" ] || continue
  k=$((k + 1)); adb push --sync "./$w" "$dev/clips/c$k.wav" >/dev/null; printf 'c%s.wav\t%s\n' "$k" "$w" >> "$out/results/names.tsv"
  if [ -f "${w%.wav}.txt" ]; then adb push --sync "./${w%.wav}.txt" "$dev/clips/c$k.txt" >/dev/null; names="$names clips/c$k.wav=clips/c$k.txt"; else names="$names clips/c$k.wav"; fi
done
[ -n "$names" ] || { echo "no clips matched: $CLIPS" >&2; exit 1; }
adb shell "cat /proc/cpuinfo | grep -m1 -i hardware; getprop ro.product.model; getprop ro.soc.model" | tr '\n' ' '; echo
k=0
for model in "$@"; do
  k=$((k + 1)); m=$(basename "$model" | tr -c 'A-Za-z0-9._-\n' _); adb push --sync "$model" "$dev/models/m$k.bin" >/dev/null
  printf 'm%s.bin\t%s\n' "$k" "$model" >> "$out/results/names.tsv"
  run() {  # tag args...
    tag=$1; shift
    adb shell "cd $dev && LD_LIBRARY_PATH=$dev ./parla-bench $* models/m$k.bin $names" > "$out/results/$m-$tag.tsv"
    sleep "$COOL"
  }
  [ "$COLD" = 1 ] && run cold -c -r 1 -t 6
  for t in $THREADS; do for c in $CTX; do for tr in $TRIM; do
    flags="-t $t -r $RUNS"
    case $c in 0) ;; app) flags="$flags -S -P" ;; *) flags="$flags -a $c" ;; esac
    [ "$tr" = 1 ] && [ "$c" != app ] && flags="$flags -T"
    run "t$t-ctx$c-trim$tr" $flags
  done; done; done
done
# Summary: per config, totals over clips of the per-clip minimum (ms), clips with any word error, fallbacks.
printf '%-44s %7s %7s %7s %7s %6s %5s\n' config load encode decode full errors fb
for f in "$out"/results/*-*.tsv; do
  awk -F'\t' -v name="$(basename "$f" .tsv)" 'NR > 1 {
      k = $1; if (!(k in full) || $16 < full[k]) { full[k] = $16; enc[k] = $11; dec[k] = $12 + $13 + $14 }
      if (!(k in load) || $9 > load[k]) load[k] = $9
      if ($18 != "-" && $18 > 0) err[k] = 1; fb[k] += $17 }
    END { for (k in full) { F += full[k]; E += enc[k]; D += dec[k]; L += load[k]; X += (k in err); B += fb[k] }
          printf "%-44s %7.0f %7.0f %7.0f %7.0f %6d %5d\n", name, L, E, D, F, X, B }' "$f"
done
[ "${KEEP:-0}" = 1 ] || adb shell "rm -rf $dev"
echo "rows: $out/results"
