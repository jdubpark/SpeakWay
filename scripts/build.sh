#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
app="$PWD/dist/SpeakWay.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/SpeakWay" "$app/Contents/MacOS/SpeakWay"
cp Resources/Info.plist "$app/Contents/Info.plist"
# Settings shows these, so an app that still runs an older build is easy to spot.
commit="$(git rev-parse --short HEAD 2>/dev/null || print unknown)"
git diff --quiet HEAD 2>/dev/null || commit+=" with local changes"
plutil -replace SpeakWayCommit -string "$commit" "$app/Contents/Info.plist"
plutil -replace SpeakWayBuildDate -string "$(date '+%Y-%m-%d %H:%M')" "$app/Contents/Info.plist"
# macOS pins Accessibility grants to the signature. An ad hoc signature changes on every
# build, so prefer a stable certificate and fall back to ad hoc only when none exists.
identity="${SPEAKWAY_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ { print $2; exit }')}"
codesign --force --options runtime --sign "${identity:--}" --entitlements Resources/SpeakWay.entitlements "$app"
printf 'Built %s from %s (signed: %s)\n' "$app" "$commit" "${identity:-ad hoc}"
if pgrep -xq SpeakWay; then
  print "SpeakWay is still running its previous build. Quit it, then open $app to use this one."
fi
