#!/usr/bin/env python3
"""Download the test PDFs listed in manifest.json into corpus/files/ and verify them."""

import argparse
import hashlib
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
MANIFEST = HERE / "manifest.json"
FILES = HERE / "files"
USER_AGENT = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
)
TIMEOUT = 60
PERMANENT_STATUS = {400, 401, 404, 410}


def problem_with(data, entry):
    """Return why data is not the expected file, or None if it is."""
    if b"%PDF-" not in data[:1024]:
        return f"no %PDF header ({len(data)} bytes, starts with {data[:24]!r})"
    digest = hashlib.sha256(data).hexdigest()
    if digest != entry["sha256"]:
        return (
            f"SHA-256 mismatch: expected {entry['sha256']} ({entry['bytes']} bytes), "
            f"got {digest} ({len(data)} bytes)"
        )
    return None


def download(url):
    request = urllib.request.Request(
        url, headers={"User-Agent": USER_AGENT, "Accept": "application/pdf,*/*;q=0.8"}
    )
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        return response.read()


def fetch(entry, retries):
    """Return (status, detail), where status is "present", "fetched" or "FAILED"."""
    target = FILES / f"{entry['id']}.pdf"
    if target.is_file() and problem_with(target.read_bytes(), entry) is None:
        return "present", ""
    error = ""
    for attempt in range(retries):
        if attempt:
            time.sleep(2**attempt)
        try:
            data = download(entry["url"])
        except urllib.error.HTTPError as exc:
            error = f"HTTP {exc.code} {exc.reason}"
            if exc.code in PERMANENT_STATUS:
                break
            continue
        except (OSError, http.client.HTTPException) as exc:
            error = f"{type(exc).__name__}: {exc}"
            continue
        error = problem_with(data, entry)
        if error is None:
            partial = target.with_suffix(".part")
            partial.write_bytes(data)
            os.replace(partial, target)
            return "fetched", f"{len(data)} bytes"
    return "FAILED", error


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ids", nargs="*", help="only these entries (default: all)")
    parser.add_argument("--jobs", type=int, default=4, help="parallel downloads (default: 4)")
    parser.add_argument("--retries", type=int, default=4, help="attempts per file (default: 4)")
    args = parser.parse_args()
    if args.jobs < 1 or args.retries < 1:
        parser.error("--jobs and --retries must be at least 1")

    entries = json.loads(MANIFEST.read_text(encoding="utf-8"))
    unknown = set(args.ids) - {entry["id"] for entry in entries}
    if unknown:
        parser.error("unknown id: " + ", ".join(sorted(unknown)))
    if args.ids:
        entries = [entry for entry in entries if entry["id"] in args.ids]

    FILES.mkdir(parents=True, exist_ok=True)
    counts = {"present": 0, "fetched": 0, "FAILED": 0}
    failures = []
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results = pool.map(lambda entry: fetch(entry, args.retries), entries)
        for entry, (status, detail) in zip(entries, results):
            counts[status] += 1
            print(f"{status:8} {entry['id']}  {detail}".rstrip(), flush=True)
            if status == "FAILED":
                failures.append((entry, detail))

    print(
        f"\n{len(entries)} files: {counts['fetched']} fetched, "
        f"{counts['present']} already present, {counts['FAILED']} failed"
    )
    for entry, detail in failures:
        print(f"FAILED {entry['id']}\n  {entry['url']}\n  {detail}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
