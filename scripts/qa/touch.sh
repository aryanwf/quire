#!/usr/bin/env bash
# Runs Tests/TouchTests in the simulator: real taps, the system's real file picker, and made-up documents.
#
# Usage: touch.sh <derived data folder> <output folder> [xcodebuild arguments]
#
# Build first: xcodebuild build-for-testing -scheme Touch. More arguments go to xcodebuild, for example
# -only-testing:TouchTests/OpeningTests.
# Pictures of failures end up in <output folder>/failures.
set -euo pipefail

build="$1" out="$2"
shift 2
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$out"

device="$("$here/simulator.sh")"
echo "The simulator is ready"

# Otherwise the keyboard first explains itself. A hardware keyboard would keep the one on the screen away.
xcrun simctl spawn "$device" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false

python3 "$here/sample_library.py" "$out/generated"
mkdir -p "$out/samples"
cp "$out"/generated/*/*.pdf "$out/samples/"

# "On My iPhone" is a folder that belongs to the Files app.
storage="$(xcrun simctl get_app_container "$device" com.apple.DocumentsApp groups | awk '$1 == "group.com.apple.FileProvider.LocalStorage" { print $2 }')"
test -n "$storage" || { echo "::error::The simulator has no \"On My iPhone\""; exit 1; }
mkdir -p "$storage/File Provider Storage"

cp "$out"/generated/*/*.pdf "$storage/File Provider Storage/"
# More files than fit on the picker's first screen would put the last ones out of reach.
python3 "$here/sample_library.py" "$out/editing" editing
cp "$out"/editing/*.pdf "$out/samples/"
python3 "$here/sample_library.py" "$out/forms" forms
cp "$out"/forms/*.pdf "$out/samples/"

# The system finds these files by a number. On a new simulator that fails for a while, and the file picker then ignores
# every tap on them. A changed file is looked up again, so this goes on until the system has found each of them.
xcrun simctl spawn "$device" log stream --level debug --predicate 'process == "LocalStorageFileProvider" AND eventMessage CONTAINS " resolve"' > "$out/files.log" &
log=$!
missing() {
  for name in "$out"/generated/*/*.pdf; do
    grep -qF "/$(basename "$name")\"" <(grep "resolved did=" "$out/files.log") || basename "$name"
  done
}
# On a slow machine this command gives up waiting for the app, which still opens.
xcrun simctl openurl "$device" "shareddocuments://$storage/File%20Provider%20Storage" > /dev/null 2>&1 &
for _ in $(seq 60); do
  sleep 5
  if [ -z "$(missing)" ]; then break; fi
  touch "$storage/File Provider Storage/"*.pdf
done
kill "$log"
if [ -n "$(missing)" ]; then echo "::error::The simulator can't find its files: $(missing | tr '\n' ' ')"; exit 1; fi
xcrun simctl terminate "$device" com.apple.DocumentsApp
echo "The documents are in place"

status=0
TEST_RUNNER_QUIRE_SAMPLES="$(cd "$out/samples" && pwd)" TEST_RUNNER_QUIRE_ON_MY_IPHONE="$storage/File Provider Storage" \
  xcodebuild test-without-building -project Quire.xcodeproj -scheme Touch -destination "id=$device" -derivedDataPath "$build" \
  -resultBundlePath "$out/touch.xcresult" -parallel-testing-enabled NO -test-timeouts-enabled YES -maximum-test-execution-time-allowance 180 \
  -collect-test-diagnostics never "$@" > "$out/test.log" 2>&1 || status=$?
grep -E "^Test Case .*(passed|failed)|^MEASURED|error: |^\*\* |Executed" "$out/test.log" || tail -n 60 "$out/test.log"

if [ "$status" -ne 0 ]; then
  xcrun xcresulttool export attachments --path "$out/touch.xcresult" --output-path "$out/failures" --only-failures >/dev/null || true
fi
for name in "$out"/generated/*/*.pdf; do
  cmp "$name" "$storage/File Provider Storage/$(basename "$name")" || { echo "::error::A chosen file was changed"; status=1; }
done
exit "$status"
