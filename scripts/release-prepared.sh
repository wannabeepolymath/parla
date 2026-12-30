#!/bin/bash
# Called by release.sh. Ship only the signed ZIP pinned for this existing draft.
# No build, checkout, tag changes, or push from the current working tree.
set -euo pipefail
die() { echo "release: $*" >&2; exit 1; }
version=$1 mode=$2
tag=v$version
repo=wannabeepolymath/parla
dmg=Parla-$version.dmg
# Never accept a replacement checksum from the working copy or build directory.
pin=$(git show "HEAD:release-notes/$tag.prepared" 2>/dev/null) || die "no prepared release for $tag"
read -r commit previous checksum <<< "$pin"
[ "$(git rev-parse "refs/tags/$tag^{commit}")" = "$commit" ] || die "local tag differs from prepared commit"
cd ".build/parla-mac-$tag" || die "missing local archive directory for $tag"
[ -f Parla.zip ] || die "missing $PWD/Parla.zip"

# Verify and submit the same private copy. Only the app goes into the DMG.
stage=$(mktemp -d "$PWD/.staple.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
cp Parla.zip "$stage/Parla.zip"
(cd "$stage" && printf '%s  Parla.zip\n' "$checksum" | shasum -a 256 -c -) || die "archive checksum mismatch"
ditto -x -k "$stage/Parla.zip" "$stage/image"
app="$stage/image/Parla.app"
codesign --verify --deep --strict "$app"
[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ] || die "wrong app version"
identity=$(security find-identity -v -p codesigning | awk '/Developer ID Application:/ {print $2;exit}')
[ -n "$identity" ] || die "no Developer ID Application certificate"
auth=(--keychain-profile "${PARLA_NOTARY_PROFILE:-parla-notary}")
if [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
  auth=(--apple-id "$APPLE_ID" --password "$APPLE_APP_PASSWORD" --team-id "$APPLE_TEAM_ID")
fi

check_draft() {
  [ "$(gh api "repos/$repo/git/ref/tags/$tag" --jq .object.sha)" = "$commit" ] || die "remote tag differs from prepared commit"
  [ "$(gh release view "$tag" -R "$repo" --json isDraft --jq .isDraft)" = true ] || die "$tag must be a draft"
  [ "$(gh api "repos/$repo/releases/latest" --jq .tag_name)" = "$previous" ] || die "check the newer GitHub release first"
}
check_draft
if [ "$mode" = check ]; then
  echo "Verified $tag archive, signature and GitHub draft. Apple credentials were not tested."
  exit 0
fi

notarize() {
  xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format json | tee "$2"
  [ "$(plutil -extract status raw "$2")" = Accepted ] || die "Apple did not accept $1"
}
notarize "$stage/Parla.zip" Parla.zip.notary.json
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl -a -t exec -v "$app"
ln -s /Applications "$stage/image/Applications"
hdiutil create -ov -volname Parla -srcfolder "$stage/image" -format UDZO "$dmg"
codesign --timestamp -s "$identity" "$dmg"
notarize "$dmg" "$dmg.notary.json"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl -a -t open --context context:primary-signature -v "$dmg"
check_draft
gh release upload "$tag" "$dmg" -R "$repo" --clobber
digest=$(shasum -a 256 "$dmg" | awk '{print $1}')
[ "$(gh release view "$tag" -R "$repo" --json assets --jq ".assets[] | select(.name == \"$dmg\") | .digest")" = "sha256:$digest" ] || die "uploaded DMG checksum mismatch"
if [ "$mode" = publish ]; then
  gh release edit "$tag" -R "$repo" --draft=false --latest
  [ "$(gh api "repos/$repo/releases/latest" --jq .tag_name)" = "$tag" ] || die "check the latest release on GitHub"
  echo "Published https://github.com/$repo/releases/tag/$tag"
else
  echo "Draft $tag ready."
fi
