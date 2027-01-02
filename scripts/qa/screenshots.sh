#!/usr/bin/env bash
# Runs a simulator build of the app and photographs its screens in light and dark mode and at the largest text size.
#
# Usage: screenshots.sh <Quire.app> <output folder>
#
# ONLY="pattern" limits the photos to names that match, for example ONLY="light-reader*".
set -euo pipefail
# For ONLY. The Mac's own bash needs it to be asked.
shopt -s extglob

app="$1"
mkdir -p "$2"
out="$(cd "$2" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"

device="$("$here/simulator.sh")"
xcrun simctl status_bar "$device" override --time 9:41 --batteryState charged --batteryLevel 100

# Otherwise the keyboard first explains itself.
xcrun simctl spawn "$device" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true

work="$(mktemp -d)"
python3 "$here/sample_library.py" "$work/samples"
mkdir "$work/few"
cp -R "$work/samples/5" "$work/samples/7" "$work/few/"
before="$(cat "$work"/samples/*/* | shasum -a 256)"

shot() { # seconds, name, launch arguments...
  local seconds="$1" name="$2"; shift 2
  # shellcheck disable=SC2053
  [[ "$name" == ${ONLY:-*} ]] || return 0
  xcrun simctl launch --terminate-running-process "$device" "$bundle" "$@" >/dev/null
  sleep "$seconds"
  xcrun simctl io "$device" screenshot "$out/$name.png" >/dev/null 2>&1
}

fresh() {
  xcrun simctl uninstall "$device" "$bundle"
  xcrun simctl install "$device" "$app"
}

fill() { # folder
  xcrun simctl launch --terminate-running-process "$device" "$bundle" -screenshot library -documents "$1" >/dev/null
  sleep "$2"
}

# Launch arguments override stored defaults, so this stands in for a manifest found by an earlier check.
newer="<$(printf '{"version":"9.9.9","build":999,"size":4200000,"sha256":"-","notes":"### Features\\n- **sample:** Placeholder note"}' | xxd -p | tr -d '\n')>"

novel="The Night Garden" atlas="An Atlas of Small Islands" mixed="Mixed Pages"

# The first launch on a new simulator is slow, and a greeting covers the top of the screen.
fresh
xcrun simctl launch "$device" "$bundle" >/dev/null
sleep 20

xcrun simctl ui "$device" appearance light
shot 3 light-library-empty -screenshot library
fill "$work/few" 8
shot 3 light-library-few -screenshot library
fresh
fill "$work/samples" 25

for mode in light dark; do
  xcrun simctl ui "$device" appearance "$mode"
  shot 5 "$mode-library" -screenshot library
  shot 4 "$mode-library-search" -screenshot library -query "an"
  shot 4 "$mode-reader" -document "$novel" -page 15
  shot 4 "$mode-reader-bare" -document "$novel" -page 15 -screenshot bare
  shot 4 "$mode-reader-night" -document "$novel" -page 15 -screenshot night
  shot 6 "$mode-search-list" -document "$novel" -screenshot search -words "garden"
  shot 6 "$mode-search-hit" -document "$novel" -screenshot search-hit -words "garden"
  shot 4 "$mode-export" -document "Lease, 14 Alder Street" -screenshot export
  shot 3 "$mode-settings" -screenshot settings
  shot 7 "$mode-edit" -document "Invoice 2041" -screenshot edit -line "2041" -text "1042"
  shot 6 "$mode-pages" -document "$novel" -page 15 -screenshot pages
  shot 6 "$mode-pages-select" -document "$novel" -page 15 -screenshot pages-select
  shot 6 "$mode-pages-changed" -document "$novel" -page 15 -screenshot pages-changed
  shot 6 "$mode-pages-crop" -document "$novel" -page 15 -screenshot pages-crop
  shot 5 "$mode-pages-library" -document "$novel" -page 15 -screenshot pages-library
  shot 5 "$mode-pages-split" -document "$novel" -page 15 -screenshot pages-split
  shot 5 "$mode-join" -screenshot join
  shot 3 "$mode-locked" -document "Bank Statement" -screenshot locked
done

xcrun simctl ui "$device" appearance light
shot 5 light-edit-mode -document "$novel" -page 15 -screenshot edit
shot 3 light-library-no-result -screenshot library -query "zebra"
shot 5 light-reader-first-page -document "$novel" -page 1 -screenshot reader
shot 5 light-reader-bookmark -document "$novel" -page 22 -screenshot bookmark
shot 6 light-reader-zoomed -document "$novel" -page 15 -screenshot zoomed
shot 6 light-reader-thousand-pages -document "$atlas" -page 998
shot 6 light-reader-plan-zoomed -document "Floor Plan" -screenshot zoomed
shot 5 light-reader-single-page -document "Invoice 2041"
shot 5 light-reader-mixed -document "$mixed" -page 2
shot 5 light-reader-mixed-rotated -document "$mixed" -page 3
shot 5 light-reader-mixed-night -document "$mixed" -page 4 -screenshot night
shot 5 light-contents -document "$novel" -page 40 -screenshot contents
shot 6 light-pages-mixed -document "$mixed" -screenshot pages
shot 6 light-pages-refused -document "$mixed" -screenshot pages-refused
shot 6 light-pages-thousand -document "$atlas" -page 998 -screenshot pages
shot 4 light-unreadable -document "Old Scan" -screenshot unreadable
shot 3 light-message -screenshot message
shot 3 light-updates -screenshot updates
shot 3 light-acknowledgements -screenshot acknowledgements
shot 4 light-update-banner -screenshot library -update.cachedManifest "$newer"
shot 6 light-update-check-error -screenshot update-check
shot 6 light-update-install-error -screenshot update-failed

# Without transparency the floating controls look as they do before iOS 26.
xcrun simctl spawn "$device" defaults write com.apple.Accessibility EnhancedBackgroundContrastEnabled -bool true
shot 4 solid-reader -document "$novel" -page 15
shot 4 solid-library -screenshot library
xcrun simctl spawn "$device" defaults write com.apple.Accessibility EnhancedBackgroundContrastEnabled -bool false

xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
shot 4 large-library -screenshot library
shot 4 large-reader -document "$novel" -page 15
shot 6 large-search-list -document "$novel" -screenshot search -words "garden"
shot 4 large-search-hit -document "$novel" -screenshot search-hit -words "garden"
shot 4 large-contents -document "$novel" -page 40 -screenshot contents
shot 4 large-export -document "$novel" -screenshot export
shot 6 large-pages -document "$novel" -page 15 -screenshot pages
shot 6 large-pages-select -document "$novel" -page 15 -screenshot pages-select
shot 6 large-pages-changed -document "$novel" -page 15 -screenshot pages-changed
shot 6 large-pages-crop -document "$novel" -page 15 -screenshot pages-crop
shot 5 large-pages-library -document "$novel" -page 15 -screenshot pages-library
shot 5 large-pages-split -document "$novel" -page 15 -screenshot pages-split
shot 5 large-join -screenshot join
shot 4 large-settings -screenshot settings
shot 4 large-updates -screenshot updates
shot 4 large-locked -document "Bank Statement" -screenshot locked
xcrun simctl ui "$device" content_size large

shot 5 light-landscape-reader -document "$novel" -page 15 -landscape YES
shot 6 light-landscape-pages -document "$novel" -page 15 -screenshot pages -landscape YES
shot 5 light-landscape-library -screenshot library -landscape YES

# Memory after a walk through a thousand pages: read one by one with a deep zoom, and all at once on the light table.
# The simulator counts more than a phone would.
walk() { # scenario, name of the picture
  local launched pid peak=0 now
  launched="$(xcrun simctl launch --terminate-running-process "$device" "$bundle" -document "$atlas" -screenshot "$1")"
  pid="${launched##* }"
  for _ in $(seq 40); do
    sleep 1
    now="$(ps -o rss= -p "$pid" | tr -d ' ')"
    [ -n "$now" ] || { echo "The app ended during the walk"; exit 1; }
    if [ "$now" -gt "$peak" ]; then peak="$now"; fi
  done
  echo "Memory during the walk ($1): at most $((peak / 1024)) MB, at the end $((now / 1024)) MB"
  # What a phone would count, without the system's own code, and the largest parts of it.
  footprint "$pid" | grep -E "phys_footprint|^ *[0-9]+ MB" | sort -u || true
  xcrun simctl io "$device" screenshot "$out/$2.png" >/dev/null 2>&1
}
# These check what the app did for their pictures, so they need all of them.
if [[ "${ONLY:-*}" == '*' ]]; then
  walk tour light-reader-after-walk
  walk pages-tour light-pages-after-walk

  # Files that "Open in" left behind, one of them locked and one damaged, belong to the library after a launch.
  data="$(xcrun simctl get_app_container "$device" "$bundle" data)"
  xcrun simctl terminate "$device" "$bundle"
  mkdir -p "$data/Documents/Inbox"
  for name in "Bank Statement" "Old Scan" "Invoice 2041"; do
    { cat "$work"/samples/*/"$name.pdf"; echo "% another copy"; } > "$data/Documents/Inbox/$name, inbox.pdf"
  done
  cp "$work"/samples/*/"Floor Plan.pdf" "$data/Documents/Inbox/...And a name with dots.pdf"
  echo "% another copy" >> "$data/Documents/Inbox/...And a name with dots.pdf"
  shot 5 light-library-inbox -screenshot library
  test -z "$(ls -A "$data/Documents/Inbox")" || { echo "Still in the Inbox:"; ls -A "$data/Documents/Inbox"; exit 1; }
  for name in "Bank Statement, inbox" "Old Scan, inbox" "Invoice 2041, inbox" "...And a name with dots"; do
    ls "$data/Library/Application Support/Documents"/*/Original/"$name.pdf" >/dev/null
  done
  echo "The Inbox was taken in"

  # These change the library, so they come last.
  shot 9 light-edited -document "Invoice 2041" -screenshot edited -line "2041" -text "1042"
  shot 5 light-edited-reopened -document "Invoice 2041"
  folder="$(dirname "$(ls "$data/Library/Application Support/Documents"/*/Original/"Invoice 2041.pdf")")/.."
  cmp -s "$folder/Original/Invoice 2041.pdf" "$folder/Working/Invoice 2041.pdf" && { echo "The edit wasn't stored"; exit 1; }
  cmp "$folder/Original/Invoice 2041.pdf" "$work"/samples/*/"Invoice 2041.pdf"
  cmp "$folder/Original/Invoice 2041.pdf" "$folder"/Versions/*.pdf
  echo "The edit was stored, with the state before it"

  shot 14 light-pages-saved -document "$novel" -page 15 -screenshot pages-saved
  folder="$(dirname "$(ls "$data/Library/Application Support/Documents"/*/Original/"$novel.pdf")")/.."
  cmp "$folder/Original/$novel.pdf" "$work"/samples/*/"$novel.pdf"
  cmp "$folder/Original/$novel.pdf" "$folder"/Versions/*.pdf
  cmp -s "$folder/Original/$novel.pdf" "$folder/Working/$novel.pdf" && { echo "The new order wasn't stored"; exit 1; }
  echo "The new order was stored, with the state before it"
  shot 8 light-pages-extracted -document "$novel" -page 30 -screenshot pages-extracted
  ls "$data/Library/Application Support/Documents"/*/Original/"Three pages.pdf" >/dev/null

  shot 5 light-unlock-wrong-password -document "Bank Statement" -password "simple"
  shot 6 light-unlocked -document "Bank Statement" -password "sample"
  folder="$(dirname "$(ls "$data/Library/Application Support/Documents"/*/Original/"Bank Statement.pdf")")/.."
  grep -q /Encrypt "$folder/Original/Bank Statement.pdf"
  if grep -q /Encrypt "$folder/Working/Bank Statement.pdf"; then echo "The working copy is still locked"; exit 1; fi
  echo "The locked document was unlocked"

  shot 3 light-library-deleted -screenshot deleted
  shot 3 light-recently-deleted -screenshot recently-deleted
fi

# The line editor. Nothing is applied before the last ones, so the documents stay as they are.
python3 "$here/sample_library.py" "$work/editing" editing
fill "$work/editing" 8
letter="Letter to the Society"
editor() { # seconds, name, arguments...
  local seconds="$1" name="$2"; shift 2
  shot "$seconds" "$name" -document "$letter" -page 1 -screenshot edit "$@"
}
dear="Dear members of the society,"
for mode in light dark large; do
  [[ "$mode" != dark ]] || xcrun simctl ui "$device" appearance dark
  [[ "$mode" != large ]] || xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
  editor 5 "$mode-editor-mode"
  shot 6 "$mode-select" -document "$letter" -page 1 -screenshot select -line "autumn"
  editor 7 "$mode-editor-open" -line "$dear"
  editor 8 "$mode-editor-typing" -line "$dear" -text "Dear friends of the society,"
  editor 8 "$mode-editor-missing" -line "$dear" -text "Dear Quiet members,"
  editor 9 "$mode-editor-matched" -line "$dear" -text "Dear Quiet members," -match YES
  editor 8 "$mode-editor-style" -line "$dear" -text "Dear friends of the society," -styling YES
  editor 9 "$mode-editor-asking" -line "Seats 24" -text "Seats 24 and more" -done YES
  shot 5 "$mode-editor-picture" -document "$letter" -page 2 -screenshot edit -tap YES
  xcrun simctl ui "$device" appearance light
  xcrun simctl ui "$device" content_size large
done
editor 8 light-editor-night -line "$dear" -text "Dear friends of the society," -night YES
editor 8 light-editor-night-missing -line "$dear" -text "Dear Quiet members," -night YES
editor 8 light-editor-turned -line "Save the date" -text "Save that date"
editor 8 light-editor-sideways -line "Sideways in the margin" -text "Sideways at the edge"
editor 8 light-editor-tiny -line "Printed by the society. Not for sale. All rights with the authors." -text "Printed by the society. Not for sale."
editor 8 light-editor-underlined -line "Underlined words keep their line." -text "Underlined words keep."
editor 8 light-editor-restyled -line "$dear" -size 19 -color 6E1F2A -styling YES
editor 8 light-editor-covered -line "Seats 24" -text "Seats 24 and standing room"
editor 8 light-editor-too-long -line "$dear" -text "Dear members of the society, and dear friends of the members of the society, and all others in the mill"
editor 8 light-landscape-editor -line "$dear" -text "Dear friends of the society," -landscape YES
shot 5 light-editor-shapes -document "$letter" -page 3 -screenshot edit -tap YES
shot 8 light-editor-turned-page -document "$mixed" -page 3 -screenshot edit -line "Turned by 90 degrees" -text "Turned by 90"
shot 9 light-editor-signed -document "Agreement" -screenshot edit -line "The fee is 400 a year." -text "The fee is 500 a year." -done YES
shot 10 light-editor-applied -document "$letter" -page 1 -screenshot edited -line "$dear" -text "Dear friends of the society,"
shot 6 light-editor-compare -document "$letter" -page 1 -screenshot compare
shot 6 light-history -document "$letter" -page 1 -screenshot history
xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
shot 6 large-history -document "$letter" -page 1 -screenshot history
xcrun simctl ui "$device" content_size large

# Marks. Each picture begins with the document as it was opened.
marker() { # seconds, name, scenario, arguments...
  local seconds="$1" name="$2" scenario="$3"; shift 3
  shot "$seconds" "$name" -document "$letter" -page 1 -screenshot "$scenario" "$@"
}
for mode in light dark large; do
  [[ "$mode" != dark ]] || xcrun simctl ui "$device" appearance dark
  [[ "$mode" != large ]] || xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
  marker 5 "$mode-mark-tools" mark
  marker 5 "$mode-mark-shapes" mark-shapes
  marker 5 "$mode-mark-stamps" mark-stamps
  marker 5 "$mode-mark-look" mark-look
  marker 5 "$mode-mark-all" mark-all
  marker 6 "$mode-mark-unsaved" mark-unsaved
  marker 9 "$mode-mark-stored" mark-stored
  marker 5 "$mode-mark-shape-selected" mark-shape
  marker 5 "$mode-mark-line-selected" mark-line
  marker 5 "$mode-mark-stamp-selected" mark-stamp
  marker 5 "$mode-mark-highlight-selected" mark-text
  marker 6 "$mode-mark-note-typing" mark-typing
  marker 5 "$mode-mark-erased" mark-erased
  shot 6 "$mode-mark-note" -document "Reviewed Lease" -page 1 -screenshot mark-note
  shot 5 "$mode-mark-question" -document "Agreement" -page 1 -screenshot mark-shape
  xcrun simctl ui "$device" appearance light
  xcrun simctl ui "$device" content_size large
done
marker 5 light-mark-reading mark-reading
shot 6 light-mark-question-reading -document "Agreement" -page 1 -screenshot mark-reading
marker 5 light-mark-night mark-all -night YES
marker 6 light-mark-night-unsaved mark-unsaved -night YES
marker 9 light-mark-night-stored mark-stored -night YES
marker 6 light-mark-live-marker mark-live-marker
marker 5 light-mark-night-tools mark -night YES
marker 6 light-mark-night-typing mark-typing -night YES
marker 5 light-landscape-mark mark -landscape YES
marker 6 light-landscape-mark-typing mark-typing -landscape YES
marker 5 light-landscape-mark-stamp mark-stamp -landscape YES
shot 5 light-mark-scan -document "$letter" -page 2 -screenshot mark-marker
shot 5 light-mark-turned-page -document "$mixed" -page 3 -screenshot mark-stamp

# Signing, with a made-up signature. The keys of the simulator answer for Face ID.
signer() { # seconds, name, scenario, keys, arguments...
  local seconds="$1" name="$2" scenario="$3" keys="$4"; shift 4
  shot "$seconds" "$name" -document "$letter" -page 1 -screenshot "$scenario" -signature-keys "$keys" "$@"
}
for mode in light dark large; do
  [[ "$mode" != dark ]] || xcrun simctl ui "$device" appearance dark
  [[ "$mode" != large ]] || xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
  for scenario in sign sign-pad sign-drawn sign-keep sign-type sign-missing sign-photo sign-found sign-unclear sign-placed sign-turned sign-date sign-saved; do
    signer 6 "$mode-$scenario" "$scenario" open
  done
  signer 6 "$mode-sign-locked" sign-locked cancel
  signer 6 "$mode-sign-question" sign-question ask
  signer 6 "$mode-sign-keep-plain" sign-keep ask
  signer 6 "$mode-sign-keep-impossible" sign-pad broken
  # What the last one kept is gone with the next. This one leaves two for the settings.
  signer 6 "$mode-sign-saved-again" sign-saved open
  shot 4 "$mode-sign-settings" -screenshot settings -signature-keys open
  xcrun simctl ui "$device" appearance light
  xcrun simctl ui "$device" content_size large
done
for scenario in sign sign-drawn sign-type sign-turned sign-saved; do signer 6 "light-night-$scenario" "$scenario" open -night YES; done
for scenario in sign sign-drawn sign-type sign-placed; do signer 7 "light-landscape-$scenario" "$scenario" open -landscape YES; done
shot 6 light-sign-turned-page -document "$mixed" -page 3 -screenshot sign-placed -signature-keys open
shot 6 light-sign-signed -document "Agreement" -page 1 -screenshot sign-placed -signature-keys open

# Forms. Each picture begins with the form as it was opened.
python3 "$here/sample_library.py" "$work/forms" forms
fill "$work/forms" 8
filler() { # seconds, name, scenario, arguments...
  local seconds="$1" name="$2" scenario="$3"; shift 3
  shot "$seconds" "$name" -document "Membership Form" -page 1 -screenshot "$scenario" -signature-keys open "$@"
}
for mode in light dark large; do
  [[ "$mode" != dark ]] || xcrun simctl ui "$device" appearance dark
  [[ "$mode" != large ]] || xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
  for scenario in form form-sign form-typing form-code form-full form-notes form-long form-missing form-menu form-other form-explained; do
    filler 8 "$mode-$scenario" "$scenario"
  done
  filler 17 "$mode-form-filled" form-filled
  shot 8 "$mode-form-question" -document "Signed Form" -page 1 -screenshot form-question
  shot 6 "$mode-form-restricted" -document "Restricted Form" -page 1 -screenshot form-question
  shot 6 "$mode-form-adobe" -document "Adobe Form" -screenshot form-adobe
  xcrun simctl ui "$device" appearance light
  xcrun simctl ui "$device" content_size large
done
filler 6 light-form-bare form-bare
filler 9 light-form-signed form-signed
filler 20 light-form-last form-last
for scenario in form form-sign form-typing form-code form-menu; do filler 8 "light-night-$scenario" "$scenario" -night YES; done
filler 17 light-night-form-filled form-filled -night YES
for scenario in form form-typing form-missing form-notes; do filler 9 "light-landscape-$scenario" "$scenario" -landscape YES; done
xcrun simctl spawn "$device" defaults write com.apple.Accessibility DarkenSystemColors -bool true
filler 7 contrast-form form
filler 7 contrast-form-sign form-sign
xcrun simctl spawn "$device" defaults write com.apple.Accessibility DarkenSystemColors -bool false
# The states that the last picture of a filled-in form left.
filler 17 light-form-filled-again form-filled
shot 6 light-form-history -document "Membership Form" -page 1 -screenshot history
xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
shot 6 large-form-history -document "Membership Form" -page 1 -screenshot history
xcrun simctl ui "$device" content_size large

# Protected files and the user's own fonts.
python3 "$here/sample_library.py" "$work/protected" protected
mkdir "$work/fonts"
cp "$here"/../../Quire/Resources/Fonts/Instrument{Sans-Regular,Sans-Bold,Serif-Italic}.ttf "$work/fonts/"
fill "$work/protected" 8
shot 5 light-editor-restricted -document "Board Minutes" -screenshot edit -tap YES
shot 5 light-mark-restricted -document "Board Minutes" -screenshot mark
look() { # prefix of the names, a document to unlock
  shot 4 "$1-locked-typing" -document "$2" -screenshot locked -typing YES
  shot 5 "$1-wrong-password" -document "$2" -screenshot locked -password "simple"
  shot 5 "$1-owner-password" -document "Board Minutes" -screenshot owner-password
  shot 6 "$1-owner-password-wrong" -document "Board Minutes" -screenshot owner-password -password "simple"
  shot 3 "$1-fonts-empty" -screenshot fonts
  [[ "$1" != light ]] || shot 5 light-landscape-wrong-password -document "$2" -screenshot locked -password "simple" -landscape YES
  shot 6 "$1-unlocked-with-warning" -document "$2" -screenshot locked -password "sample"
}
look light "Deed of Gift"
shot 4 light-certificate -document "Staff Record" -screenshot locked
xcrun simctl ui "$device" appearance dark
look dark "Deed of Sale"
xcrun simctl ui "$device" appearance light
xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
look large "Partnership Deed"
xcrun simctl launch --terminate-running-process "$device" "$bundle" -screenshot fonts -fonts "$work/fonts" >/dev/null
sleep 5
shot 3 large-fonts -screenshot fonts
xcrun simctl ui "$device" content_size large
shot 3 light-fonts -screenshot fonts
xcrun simctl ui "$device" appearance dark
shot 3 dark-fonts -screenshot fonts
xcrun simctl ui "$device" appearance light

test "$before" = "$(cat "$work"/samples/*/* | shasum -a 256)" || { echo "An opened file was changed"; exit 1; }
xcrun simctl shutdown "$device"

# Marks, signing and forms on the narrowest phone, 375 points wide.
runtime="$(xcrun simctl list devices --json | python3 -c '
import json, sys
print(next(r for r, phones in json.load(sys.stdin)["devices"].items() if any(d["udid"] == sys.argv[1] for d in phones)))' "$device")"
device="$(xcrun simctl create "Narrow" com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation "$runtime" ||
  xcrun simctl create "Narrow" com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini "$runtime")"
xcrun simctl bootstatus "$device" -b >/dev/null
xcrun simctl spawn "$device" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
xcrun simctl install "$device" "$app"
xcrun simctl launch "$device" "$bundle" >/dev/null
sleep 20
xcrun simctl ui "$device" appearance light
fill "$work/editing" 15
fill "$work/forms" 10
for scenario in mark mark-shapes mark-stamps mark-look mark-shape mark-line mark-typing mark-all; do
  marker 6 "narrow-$scenario" "$scenario"
done
marker 6 narrow-mark-night mark -night YES
marker 6 narrow-mark-look-night mark-look -night YES
xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
marker 6 narrow-large-mark mark
marker 6 narrow-large-mark-look mark-look
for scenario in sign sign-drawn sign-keep sign-type sign-placed sign-saved; do signer 6 "narrow-large-$scenario" "$scenario" open; done
signer 6 narrow-large-sign-locked sign-locked cancel
xcrun simctl ui "$device" content_size large
for scenario in sign sign-drawn sign-keep sign-type sign-photo sign-placed sign-turned sign-saved; do signer 6 "narrow-$scenario" "$scenario" open; done
signer 6 narrow-sign-night sign open -night YES
signer 6 narrow-sign-locked sign-locked cancel
for scenario in form form-sign form-typing form-code form-missing form-menu form-explained; do filler 9 "narrow-$scenario" "$scenario"; done
shot 9 narrow-form-question -document "Signed Form" -page 1 -screenshot form-question
xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large
for scenario in form-sign form-typing form-missing form-explained; do filler 9 "narrow-large-$scenario" "$scenario"; done
shot 9 narrow-large-form-question -document "Signed Form" -page 1 -screenshot form-question
xcrun simctl ui "$device" content_size large
xcrun simctl delete "$device"
