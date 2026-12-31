# Updating

Every push to `main` that touches the app publishes two releases to the update feed: a permanent `vX.Y.Z` and the rolling `latest`, which holds `Quire.ipa`, `source.json` (a SideStore source), `icon.png` and `version.json`. `version.json` is uploaded last, so it never describes an IPA that isn't there. The version comes from the commit messages (`scripts/next-version.py`), the build number from the workflow run.

## In the app

The app reads `version.json` at launch or when it returns to the foreground, at most every 6 hours, and shows a banner if the version, or the build of the same version, is newer.

Installing works only full screen inside LiveContainer. In a multitask window it is refused, and anywhere else the app offers the release link.

1. Download the IPA. Check its size and SHA-256 against `version.json`.
2. Unpack it next to the installed app, in a folder whose name doesn't end in `.app`, so LiveContainer doesn't list it. Paths and links that leave the app are refused.
3. Check the bundle ID, version and build.
4. Copy the installed app's `LCAppInfo.plist` into the new one with `LCPatchRevision = -1`. That keeps LiveContainer's settings and data container, and makes it patch and sign the app again.
5. Rename the installed app to `.<folder>.previous`, then the new one to the old folder name. If the second rename fails, the first is undone.
6. Reopen LiveContainer. The user must tap the app in its list, because other ways of launching skip signing. The next launch deletes the previous version.

Documents and settings live outside the app folder and aren't touched.

## The feed

`Config/App.xcconfig` is the only place that names the feed. The app gets it through `Info.plist`, the workflow through `scripts/release/config.py`.

The feed repo is private, so GitHub answers 404 to anonymous requests. The app says so and carries on. A token entered in Settings › Updates does work: the app then uses the GitHub API, which serves private release assets. It needs a fine-grained token limited to the feed repo with read-only access to Contents. The direct IPA link, LiveContainer's install link and the SideStore source can't use a token and need a public feed.

To publish to a separate public repo:

1. Create the repo with at least one commit.
2. Set `UPDATE_FEED_REPO` (and `UPDATE_FEED_OWNER` if it differs) and `UPDATE_FEED_ACCESS = public`.
3. Add a secret `FEED_TOKEN`, a fine-grained token with write access to that repo's Contents.

If this repo itself becomes public, only `UPDATE_FEED_ACCESS` changes. Installed copies keep using the feed they were built with, so the first build with a new feed has to be installed by hand, or through the old feed with a token.
Release notes are made from commit subjects and become visible with the feed.
