#!/usr/bin/env python3
"""Write a small PDF for screenshots: a plain page, a rotated page and a cropped page."""

import sys

LINES = ["The quick brown fox jumps over the lazy dog.", "Sphinx of black quartz, judge my vow.", "0123456789 (sample)"]


def content(title):
    text = [f"BT /F1 28 Tf 72 700 Td ({title}) Tj /F1 14 Tf"]
    text += [f"0 -32 Td ({line.replace('(', chr(92) + '(').replace(')', chr(92) + ')')}) Tj" for line in LINES]
    return ("\n".join(text) + " ET\n0.43 0.12 0.16 RG 3 w 40 40 532 712 re S").encode()


pages = [("Page one", ""), ("Page two, rotated", "/Rotate 90"), ("Page three, cropped", "/CropBox [36 396 576 756]")]
objects = [b"<< /Type /Catalog /Pages 2 0 R >>", None, b"<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>"]
kids = []
for title, extra in pages:
    stream = content(title)
    objects.append(b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream")
    objects.append(f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] {extra} /Contents {len(objects)} 0 R /Resources << /Font << /F1 3 0 R >> >> >>".encode())
    kids.append(f"{len(objects)} 0 R")
objects[1] = f"<< /Type /Pages /Kids [{' '.join(kids)}] /Count {len(kids)} >>".encode()

out = bytearray(b"%PDF-1.4\n")
offsets = []
for number, body in enumerate(objects, 1):
    offsets.append(len(out))
    out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
start = len(out)
out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, start)
with open(sys.argv[1], "wb") as handle:
    handle.write(out)
