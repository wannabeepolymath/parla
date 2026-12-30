"""Exercise release routing without real accounts, signing, notarization or uploads."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
ARCHIVE = b"synthetic signed archive"
SHA = hashlib.sha256(ARCHIVE).hexdigest()
STUB = r'''#!/bin/bash
set -eu
tool=${0##*/}
echo "$tool ${1:-} ${2:-}" >> "$LOG"
case "$tool $1" in
  'git branch') echo main ;;
  'git status') echo ' M android/unfinished.kt' ;;
  'git show') echo "abc123 v0.10.1 $PIN" ;;
  'git rev-parse') echo abc123 ;;
  'gh api')
    case "$2" in
      */git/ref/tags/v0.11.1) echo "${REMOTE:-abc123}" ;;
      */releases/latest) if test -f published; then echo v0.11.1; else echo v0.10.1; fi ;;
      *) exit 1 ;;
    esac ;;
  'gh release')
    case "$2" in
      view) if [[ "$*" == *isDraft* ]]; then echo "${DRAFT:-true}"; else echo "sha256:${DIGEST:-$PIN}"; fi ;;
      upload) test -f "$4" ;;
      edit) touch published ;;
      *) exit 1 ;;
    esac ;;
  'ditto -x') mkdir -p "$4/Parla.app/Contents" ;;
  'codesign --verify'|'codesign --timestamp'|'spctl -a'|'xcrun stapler') ;;
  'plutil -extract') if [ "$2" = status ]; then echo "${STATUS:-Accepted}"; else echo 0.11.1; fi ;;
  'security find-identity') echo '1) fixture "Developer ID Application: Test"' ;;
  'xcrun notarytool') test "$2" = submit; echo '{}' ;;
  'hdiutil create') cp Parla.zip "${!#}" ;;
  *) exit 1 ;;
esac
'''


class PreparedRelease(unittest.TestCase):
    def invoke(self, *args, **settings):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'scripts').mkdir()
            for name in ['release.sh', 'release-prepared.sh']:
                shutil.copy(SCRIPTS / name, root / 'scripts')
            for tool in 'git gh ditto codesign spctl plutil security xcrun hdiutil'.split():
                stub = root / tool
                stub.write_text(STUB)
                stub.chmod(0o700)
            stage = root / '.build/parla-mac-v0.11.1'
            stage.mkdir(parents=True)
            (stage / 'Parla.zip').write_bytes(ARCHIVE)
            log = root / 'calls'
            env = dict(PATH=f'{root}:/usr/bin:/bin', LOG=str(log), PIN=SHA)
            result = subprocess.run(['/bin/bash', 'scripts/release.sh', '0.11.1', *args],
                                    env={**env, **settings}, cwd=root, capture_output=True, text=True)
            self.assertFalse(list(stage.glob('.staple.*')))
            return result, log.read_text() if log.exists() else ''

    def test_standard_release_still_requires_clean_checkout(self):
        result, calls = self.invoke('yes')
        self.assertIn('uncommitted changes', result.stderr)
        self.assertNotIn('gh release', calls)

    def test_prepared_check_is_read_only_and_publish_requires_yes(self):
        for args, submits, uploads, publishes in [
            (('prepared', 'check'), 0, 0, 0),
            (('prepared',), 2, 1, 0),
            (('prepared', 'yes'), 2, 1, 1),
        ]:
            with self.subTest(args=args):
                result, calls = self.invoke(*args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls.count('xcrun notarytool submit'), submits)
                self.assertEqual(calls.count('gh release upload'), uploads)
                self.assertEqual(calls.count('gh release edit'), publishes)

    def test_mismatches_stop_before_publication(self):
        for settings in [dict(PIN='0'*64), dict(REMOTE='wrong'), dict(DRAFT='false'),
                         dict(STATUS='Invalid'), dict(DIGEST='0'*64)]:
            with self.subTest(settings=settings):
                result, calls = self.invoke('prepared', 'yes', **settings)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('gh release edit', calls)
                if 'DIGEST' not in settings:
                    self.assertNotIn('gh release upload', calls)
                if 'STATUS' not in settings and 'DIGEST' not in settings:
                    self.assertNotIn('xcrun notarytool', calls)

    def test_conflicting_modes_never_publish(self):
        result, calls = self.invoke('prepared', 'check', 'yes')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(calls)


if __name__ == '__main__':
    unittest.main()
