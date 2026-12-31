import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, HERE)

import config  # noqa: E402
import feed  # noqa: E402

FAKE_GH = """#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a") as log:
    log.write(" ".join(os.path.basename(a) if a.startswith("/") else a for a in args) + "\\n")
if args[:2] == ["release", "view"]:
    if os.environ["GH_EXISTS"] == "0" and "--json" not in args:
        sys.exit(1)
    if "--json" in args and os.environ["GH_EXISTS"] == "1":
        print("Quire.ipa\\nversion.json")
elif args[0] == "api" and "--jq" in args:
    print("https://api.github.com/assets/1")
"""


class FeedTest(unittest.TestCase):
    def test_manifests_describe_the_ipa(self):
        with tempfile.TemporaryDirectory() as folder:
            ipa = os.path.join(folder, "app.ipa")
            with open(ipa, "wb") as handle:
                handle.write(b"abc")
            settings = config.load()
            manifest, source = feed.manifests(settings, ipa, "1.2.0", 7, "- note", "c0ffee", "2030-01-01T00:00:00Z")
        self.assertEqual(manifest["size"], 3)
        self.assertEqual(manifest["sha256"], "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        self.assertEqual(manifest["bundleID"], settings["APP_BUNDLE_ID"])
        self.assertTrue(manifest["ipaURL"].endswith(f"/{settings['UPDATE_FEED_TAG']}/{settings['UPDATE_FEED_IPA']}"))
        version = source["apps"][0]["versions"][0]
        self.assertEqual((version["size"], version["sha256"]), (manifest["size"], manifest["sha256"]))
        self.assertEqual(version["downloadURL"], manifest["ipaURL"])
        self.assertEqual(source["apps"][0]["bundleIdentifier"], manifest["bundleID"])


class PublishTest(unittest.TestCase):
    def publish(self, exists, repository):
        with tempfile.TemporaryDirectory() as folder:
            for name, content in (("gh", FAKE_GH), ("app.ipa", "abc"), ("notes.md", "- note")):
                with open(os.path.join(folder, name), "w") as handle:
                    handle.write(content)
            os.chmod(os.path.join(folder, "gh"), 0o755)
            log = os.path.join(folder, "log")
            env = dict(os.environ, PATH=f"{folder}:{os.environ['PATH']}", GH_LOG=log, GH_EXISTS=exists, GITHUB_REPOSITORY=repository)
            subprocess.run(
                ["bash", os.path.join(HERE, "publish.sh"), os.path.join(folder, "app.ipa"), "1.2.0", "7", os.path.join(folder, "notes.md"), "c0ffee"],
                check=True, env=env, stdout=subprocess.DEVNULL)
            with open(log) as handle:
                return handle.read().splitlines()

    def position(self, calls, *words):
        return next(i for i, call in enumerate(calls) if all(word in call for word in words))

    def test_manifest_is_removed_first_and_uploaded_last(self):
        settings = config.load()
        own = f"{settings['UPDATE_FEED_OWNER']}/{settings['UPDATE_FEED_REPO']}"
        calls = self.publish("1", own)
        removed = self.position(calls, "delete-asset", "version.json")
        ipa = self.position(calls, "upload latest", settings["UPDATE_FEED_IPA"])
        manifest = self.position(calls, "upload latest", "version.json")
        self.assertLess(removed, ipa)
        self.assertLess(ipa, manifest)
        self.assertEqual(manifest, len(calls) - 1)
        self.assertTrue(any("git/refs/tags/latest" in call for call in calls))

    def test_first_publish_creates_both_releases(self):
        calls = self.publish("0", "somebody/else")
        self.position(calls, "release create v1.2.0", "--latest=false")
        self.position(calls, "release create latest")
        # A separate feed repo doesn't contain the built commit.
        self.assertFalse(any("c0ffee" in call for call in calls))


class SourceTest(unittest.TestCase):
    def test_info_plist_carries_the_feed(self):
        with open(os.path.join(ROOT, "Quire", "Resources", "Info.plist"), encoding="utf-8") as handle:
            plist = handle.read()
        for key in config.KEYS:
            self.assertIn(f"$({key})", plist)


if __name__ == "__main__":
    unittest.main()
