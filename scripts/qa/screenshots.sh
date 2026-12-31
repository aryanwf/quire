#!/usr/bin/env bash
# Runs a simulator build of the app and photographs its screens in light and dark mode.
#
# Usage: screenshots.sh <Quire.app> <output folder>
set -euo pipefail

app="$1"
mkdir -p "$2"
out="$(cd "$2" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"

device="$(xcrun simctl list devices available --json | python3 -c '
import json, sys
runtimes = json.load(sys.stdin)["devices"]
ios = sorted((r for r in runtimes if ".iOS-" in r and runtimes[r]), key=lambda r: [int(n) for n in r.rsplit("iOS-", 1)[1].split("-")])
phones = [d for d in runtimes[ios[-1]] if d["name"].startswith("iPhone")]
pick = next((d for d in phones if d["name"] == "iPhone 17"), phones[0])
print(pick["udid"]); print(pick["name"], ios[-1], file=sys.stderr)')"
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b >/dev/null
xcrun simctl status_bar "$device" override --time 9:41 --batteryState charged --batteryLevel 100
# A new simulator greets with a notification. Let it pass before the first photo.
sleep 20

python3 "$here/sample_pdf.py" "$out/Sample.pdf"
before="$(shasum -a 256 "$out/Sample.pdf")"

shot() { # name, launch arguments...
  local name="$1"; shift
  xcrun simctl launch --terminate-running-process "$device" "$bundle" "$@" >/dev/null
  sleep 8
  xcrun simctl io "$device" screenshot "$out/$name.png" >/dev/null 2>&1
}

# Launch arguments override stored defaults, so this stands in for a manifest found by an earlier check.
newer="<$(printf '{"version":"9.9.9","build":999,"size":4200000,"sha256":"-","notes":"### Features\\n- **sample:** Placeholder note"}' | xxd -p | tr -d '\n')>"

for mode in light dark; do
  xcrun simctl ui "$device" appearance "$mode"
  xcrun simctl uninstall "$device" "$bundle"
  xcrun simctl install "$device" "$app"
  shot "$mode-1-empty"
  shot "$mode-2-document" -document "$out/Sample.pdf"
  shot "$mode-3-restored-after-relaunch"
  shot "$mode-7-update-banner" -update.cachedManifest "$newer"
  shot "$mode-4-settings" -screenshot settings
  shot "$mode-5-update-check-error" -screenshot update-check
  shot "$mode-6-update-install-error" -screenshot update-failed
done
xcrun simctl ui "$device" content_size accessibility-extra-large
shot "large-text-document" -document "$out/Sample.pdf"
shot "large-text-update-check-error" -screenshot update-check

test "$before" = "$(shasum -a 256 "$out/Sample.pdf")" || { echo "The opened file was changed"; exit 1; }
rm "$out/Sample.pdf"
xcrun simctl shutdown "$device"
