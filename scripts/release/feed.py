#!/usr/bin/env python3
"""Write version.json (read by the in-app updater) and source.json (a SideStore source) for one IPA."""

import argparse
import datetime
import hashlib
import json
import os

import config


def digest(path):
    sha = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            sha.update(chunk)
    return os.path.getsize(path), sha.hexdigest()


def manifests(settings, ipa, version, build, notes, commit, published_at, asset_api_url=None):
    size, sha256 = digest(ipa)
    feed = f"https://github.com/{settings['UPDATE_FEED_OWNER']}/{settings['UPDATE_FEED_REPO']}"
    download = f"{feed}/releases/download/{settings['UPDATE_FEED_TAG']}"
    ipa_url = f"{download}/{settings['UPDATE_FEED_IPA']}"
    name = settings["APP_DISPLAY_NAME"]
    bundle_id = settings["APP_BUNDLE_ID"]

    manifest = {
        "version": version,
        "build": build,
        "versionString": f"{version} ({build})",
        "notes": notes,
        "size": size,
        "sha256": sha256,
        "bundleID": bundle_id,
        "ipaURL": ipa_url,
        "publishedAt": published_at,
        "commit": commit,
    }
    if asset_api_url:
        manifest["ipaAssetAPIURL"] = asset_api_url

    summary = "A quiet, precise PDF editor."
    source = {
        "name": name,
        "identifier": f"{bundle_id}.source",
        "subtitle": summary,
        "website": feed,
        "iconURL": f"{download}/icon.png",
        "tintColor": "#6E1F2A",
        "apps": [{
            "name": name,
            "bundleIdentifier": bundle_id,
            "developerName": settings["UPDATE_FEED_OWNER"],
            "subtitle": summary,
            "localizedDescription": f"{summary} Works offline, without an account.",
            "iconURL": f"{download}/icon.png",
            "tintColor": "#6E1F2A",
            "category": "utilities",
            "screenshots": [],
            "versions": [{
                "version": version,
                "buildVersion": str(build),
                "date": published_at,
                "localizedDescription": notes,
                "downloadURL": ipa_url,
                "size": size,
                "sha256": sha256,
                "minOSVersion": "17.0",
            }],
            "appPermissions": {"entitlements": [], "privacy": {}},
        }],
        "news": [],
    }
    return manifest, source


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ipa", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True, type=int)
    parser.add_argument("--notes-file", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--asset-api-url")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    with open(args.notes_file, encoding="utf-8") as handle:
        notes = handle.read().strip()
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest, source = manifests(config.load(), args.ipa, args.version, args.build, notes, args.commit, now, args.asset_api_url)
    for name, content in (("version.json", manifest), ("source.json", source)):
        with open(os.path.join(args.out, name), "w", encoding="utf-8") as handle:
            json.dump(content, handle, indent=2, ensure_ascii=False)
            handle.write("\n")


if __name__ == "__main__":
    main()
