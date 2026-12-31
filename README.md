# Quire

A quiet, precise PDF editor for iPhone. Tap a sentence, type, and it looks as if it was always there.

Offline, no account, no tracking. Made for SideStore and LiveContainer. *Quire* is a working title.

Status: Step 0, proving the font engine. The app opens, shows and exports PDFs. Editing isn't connected yet.

## Building

The app is built by GitHub Actions as an unsigned IPA. On a Mac: `brew install xcodegen && xcodegen && open Quire.xcodeproj`. The name, bundle ID and update feed are set in `Config/App.xcconfig`.

The updater, the working copies and the colour contrast are tested without a Mac:

    docker run --rm -v "$PWD:/src" -w /src swift:6.3-noble swift test

How the app updates itself: [docs/UPDATING.md](docs/UPDATING.md). Instrument Serif and Instrument Sans are used under the SIL Open Font License.
