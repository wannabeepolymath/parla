#!/bin/sh
# Mac proxy of the phone's recognition: builds parla-bench from android/native on the host CPU (no Metal, no
# Accelerate, same whisper params as bridge.cpp) and runs it. usage: bench-host.sh [parla-bench args...]
# Apple clang's default arm64 target (apple-m1: dotprod + fp16) matches the phone's android_armv8.2_2 variant.
# ponytail: the Mac cannot model big.LITTLE thread effects; thread counts need bench-device.sh.
# If the newest macOS SDK cannot link, pass SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
out=${PARLA_BENCH_BUILD:-"$here/app/build/host-bench"}
[ -f "$out/CMakeCache.txt" ] || cmake -S "$here/native" -B "$out" -DCMAKE_BUILD_TYPE=Release -DPARLA_BENCH=ON ${SDKROOT:+-DCMAKE_OSX_SYSROOT=$SDKROOT} >/dev/null
cmake --build "$out" --target parla-bench -j 8 >/dev/null
exec "$out/parla-bench" "$@"
