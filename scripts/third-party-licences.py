#!/usr/bin/env python3
"""Collect the licence texts of everything linked into the app in one file.

Usage: third-party-licences.py <prefix built from core/deps> <output>
"""

import html
import re
import sys
from pathlib import Path

NAMES = {"zlib": "zlib", "jpeg": "libjpeg-turbo", "qpdf": "qpdf", "freetype": "FreeType", "harfbuzz": "HarfBuzz"}


def rust_notices(page):
    """The Rust notices repeat a few licence texts hundreds of times. Each text is kept once."""
    page = re.sub(r"<(style|head)\b.*?</\1>", "", page, flags=re.S)
    seen = {}

    def once(match):
        text = html.unescape(re.sub(r"<[^>]+>", "", match.group(1))).strip()
        key = " ".join(text.split())
        if not key:
            return ""
        if key in seen:
            return f"\n(Text {seen[key]} above.)\n"
        seen[key] = len(seen) + 1
        return html.escape(f"\n(Text {seen[key]})\n{text}\n")

    page = re.sub(r"<pre\b[^>]*>(.*?)</pre>", once, page, flags=re.S)
    return re.sub(r"\n\s*\n\s*\n+", "\n\n", html.unescape(re.sub(r"<[^>]+>", "", page)))


def read(path):
    text = path.read_text(encoding="utf-8", errors="replace")
    text = rust_notices(text) if path.suffix == ".html" else text
    # The app finds the licences by the long rules around their names, so rules inside a text are shortened.
    return re.sub(r"^={41,}$", "=" * 40, text, flags=re.M)


prefix = Path(sys.argv[1])
parts = []
for folder, name in NAMES.items():
    files = sorted((prefix / "licences" / folder).iterdir())
    if not files:
        sys.exit(f"no licence for {name}")
    parts += [(f"{name}: {file.name}" if len(files) > 1 else name, read(file)) for file in files]
pdfium = sorted((prefix / "pdfium" / "licenses").iterdir())
if not any(file.name == "pdfium.txt" for file in pdfium):
    sys.exit("no licence for PDFium")
parts.append(("PDFium, prebuilt by pdfium-binaries", read(prefix / "pdfium" / "LICENSE")))
parts += [("PDFium" if file.stem == "pdfium" else f"Part of PDFium: {file.name.removesuffix('.txt').removesuffix('.html')}", read(file)) for file in pdfium]

if len({title for title, _ in parts}) < len(parts):
    sys.exit("two licences have the same name")
rule = "=" * 72
Path(sys.argv[2]).write_text(
    "This app contains the following software.\n\n" + "\n".join(f"  {title}" for title, _ in parts) + "\n"
    + "".join(f"\n{rule}\n{title}\n{rule}\n\n{text.strip()}\n" for title, text in parts), encoding="utf-8")
