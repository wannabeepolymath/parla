#!/bin/bash
# Run the macOS suite with fresh, private fixtures. Forward SwiftPM test options.
set -euo pipefail
cd "$(dirname "$0")/.."

# Meeting storage rejects symlink ancestors and paths over 12 components.
root=$(mktemp -d /private/tmp/parla-tests.XXXXXXXX)
trap 'rm -rf "$root"' EXIT

export TMPDIR="$root/fixtures/"
export PARLA_CATALOG_TEST_PARENT="$TMPDIR"
export PARLA_TEST_FIXTURE_MANIFEST="$root/general-fixtures.jsonl"
export PARLA_B21_FIXTURE_ROOT="$root/b21"
export PARLA_B21_EVIDENCE="$root/b21-evidence.jsonl"
export PARLA_B26_FIXTURE_ROOT="$root/b26"
export PARLA_MEETING_OWNED_RUN_ROOT="$root"
export PARLA_MEETING_FIXTURE_MANIFEST="$root/meeting-fixtures.jsonl"

# Tests append to existing files. Keep the private modes local to setup.
(
  umask 077
  mkdir "$TMPDIR" "$PARLA_B21_FIXTURE_ROOT" "$PARLA_B26_FIXTURE_ROOT"
  touch "$PARLA_TEST_FIXTURE_MANIFEST" "$PARLA_B21_EVIDENCE" "$PARLA_MEETING_FIXTURE_MANIFEST"
)

swift test "$@"
