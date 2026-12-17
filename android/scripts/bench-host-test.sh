#!/bin/sh
# Host check for parla-bench: a model that fails to load exits with an error in every mode, never a crash.
# usage: bench-host-test.sh (builds through bench-host.sh; pass SDKROOT as it describes)
set -u
here=$(cd "$(dirname "$0")" && pwd)
for mode in "" -S -c; do
  sh "$here/bench-host.sh" $mode /nonexistent/model.bin /nonexistent/clip.wav >/dev/null 2>"${TMPDIR:-/tmp}/bench-host-test.err"
  code=$?
  [ "$code" = 1 ] && grep -q 'model load failed' "${TMPDIR:-/tmp}/bench-host-test.err" || { echo "FAIL: mode '${mode:-default}' exited $code" >&2; exit 1; }
done
echo "bench-host-test: PASS"
