# Quire

A quiet, precise PDF editor for iPhone. Tap a sentence, type, and it looks as if it was always there.

Offline, no account, no tracking. Made for SideStore and LiveContainer. *Quire* is a working title.

Status: the app keeps a library of PDFs, reads them, changes single lines of text and exports them.

## Building

The app is built by GitHub Actions as an unsigned IPA. On a Mac: `brew install xcodegen cmake ninja && scripts/build-ios-deps.sh && xcodegen && open Quire.xcodeproj`. The name, bundle ID and update feed are set in `Config/App.xcconfig`.

The updater, the library, document versions, page layout, text search and colour contrast are tested without a Mac:

    docker run --rm -v "$PWD:/src" -w /src swift:6.3-noble swift test

The `Touch` workflow uses the app in the simulator by touch: the system's file picker, the Files app, reading, editing, sharing and exporting. The tests are in `Tests/TouchTests`, and a new test class there runs by itself. On a Mac, build the scheme `Touch` and run `scripts/qa/touch.sh`. Pictures of failures are in the artifacts of the run.

Screenshots come from the `App` workflow: run it by hand, or label a pull request `screenshots`. They use made-up documents from `scripts/qa/sample_library.py`.

The engine, and how to build and test it: [docs/ENGINE.md](docs/ENGINE.md). How the app updates itself: [docs/UPDATING.md](docs/UPDATING.md). Instrument Serif and Instrument Sans are used under the SIL Open Font License.
