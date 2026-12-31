#!/usr/bin/env bash
# Publishes one IPA to the feed named in Config/App.xcconfig: a permanent vX.Y.Z release and the rolling
# release the app checks. Needs GH_TOKEN with write access to the feed repo.
#
# Usage: publish.sh <ipa> <version> <build> <notes file> <commit>
set -euo pipefail

ipa="$1" version="$2" build="$3" notes="$4" commit="$5"
root="$(cd "$(dirname "$0")/../.." && pwd)"
eval "$(python3 "$root/scripts/release/config.py" | sed "s/=\(.*\)/='\1'/")"

feed="$UPDATE_FEED_OWNER/$UPDATE_FEED_REPO"
tag="$UPDATE_FEED_TAG"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cp "$ipa" "$work/$UPDATE_FEED_IPA"
cp "$ipa" "$work/${UPDATE_FEED_IPA%.ipa}-$version.ipa"
cp "$root/Quire/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" "$work/icon.png"

# In the source repo a release belongs to the built commit. A separate feed repo doesn't have that commit.
target=()
if [ "$feed" = "${GITHUB_REPOSITORY:-$feed}" ]; then target=(--target "$commit"); fi

ensure_release() { # tag, title, latest flag
  if gh release view "$1" --repo "$feed" >/dev/null 2>&1; then
    gh release edit "$1" --repo "$feed" --title "$2" --notes-file "$notes" "$3"
  else
    gh release create "$1" --repo "$feed" "${target[@]}" --title "$2" --notes-file "$notes" "$3"
  fi
}

ensure_release "v$version" "$APP_DISPLAY_NAME $version" --latest=false
gh release upload "v$version" "$work/${UPDATE_FEED_IPA%.ipa}-$version.ipa" --repo "$feed" --clobber

ensure_release "$tag" "$APP_DISPLAY_NAME $version ($build)" --latest
if [ ${#target[@]} -gt 0 ]; then
  gh api --method PATCH "repos/$feed/git/refs/tags/$tag" -f sha="$commit" -F force=true --silent
fi

# The manifest goes first and comes back last, so it never describes an IPA that isn't there.
if gh release view "$tag" --repo "$feed" --json assets --jq '.assets[].name' | grep -qx version.json; then
  gh release delete-asset "$tag" version.json --repo "$feed" --yes
fi
gh release upload "$tag" "$work/$UPDATE_FEED_IPA" "$work/icon.png" --repo "$feed" --clobber
asset="$(gh api "repos/$feed/releases/tags/$tag" --jq ".assets[] | select(.name == \"$UPDATE_FEED_IPA\") | .url")"
test -n "$asset"
python3 "$root/scripts/release/feed.py" --ipa "$ipa" --version "$version" --build "$build" \
  --notes-file "$notes" --commit "$commit" --asset-api-url "$asset" --out "$work"
gh release upload "$tag" "$work/source.json" --repo "$feed" --clobber
gh release upload "$tag" "$work/version.json" --repo "$feed" --clobber
echo "Published $version ($build) to $feed"
