#!/usr/bin/env bash
# Starts the newest iPhone simulator, an iPhone 17 if there is one, and prints its identifier. IOS="26-4" asks for
# that version.
set -euo pipefail

device="$(xcrun simctl list devices available --json | python3 -c '
import json, os, sys
runtimes = json.load(sys.stdin)["devices"]
ios = sorted((r for r in runtimes if ".iOS-" + os.environ.get("IOS", "") in r and runtimes[r]), key=lambda r: [int(n) for n in r.rsplit("iOS-", 1)[1].split("-")])
phones = [d for d in runtimes[ios[-1]] if d["name"].startswith("iPhone")]
pick = next((d for d in phones if d["name"] == "iPhone 17"), phones[0])
print(pick["udid"]); print(pick["name"], ios[-1], file=sys.stderr)')"
xcrun simctl bootstatus "$device" -b >&2
echo "$device"
