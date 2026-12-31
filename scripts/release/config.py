#!/usr/bin/env python3
"""Read Config/App.xcconfig, the one place that names the app and its update feed.

Prints KEY=value lines for a shell or for $GITHUB_ENV.
"""

import os
import re

PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Config", "App.xcconfig")
KEYS = [
    "APP_DISPLAY_NAME", "APP_BUNDLE_ID",
    "UPDATE_FEED_OWNER", "UPDATE_FEED_REPO", "UPDATE_FEED_TAG", "UPDATE_FEED_IPA", "UPDATE_FEED_ACCESS",
]


def load(path=PATH):
    with open(path, encoding="utf-8") as handle:
        values = dict(re.findall(r"^(\w+)[ \t]*=[ \t]*(.*?)[ \t]*$", handle.read(), re.MULTILINE))
    missing = [key for key in KEYS if not values.get(key)]
    if missing:
        raise SystemExit(f"{path} is missing {', '.join(missing)}")
    if values["UPDATE_FEED_ACCESS"] not in ("public", "private"):
        raise SystemExit("UPDATE_FEED_ACCESS must be public or private")
    return {key: values[key] for key in KEYS}


if __name__ == "__main__":
    for key, value in load().items():
        print(f"{key}={value}")
