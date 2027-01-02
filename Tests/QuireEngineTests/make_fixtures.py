#!/usr/bin/env python3
"""Write the PDFs for QuireEngineTests into a folder. Needs fontTools. Uses only the app's own open fonts."""

import hashlib
import io
import sys
import zlib
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont

FONTS = Path(__file__).resolve().parents[2] / "Quire/Resources/Fonts"
WORDS = "the quiet reader opens a long report and finds every page in its place while the evening light fades".split()


def cut(name, text):
    """A font with only the letters of `text`, as most programs embed it."""
    font = TTFont(FONTS / name)
    options = subset.Options()
    options.hinting = False
    options.layout_features = []
    options.name_IDs = ["*"]
    cutter = subset.Subsetter(options)
    cutter.populate(text=text)
    cutter.subset(font)
    out = io.BytesIO()
    font.save(out)
    return out.getvalue()


PADDING = bytes.fromhex("28bf4e5e4e758a4164004e56fffa01082e2e00b6d0683e802f0ca9fe6453697a")


def rc4(key, data):
    state, j, out = list(range(256)), 0, bytearray()
    for i in range(256):
        j = (j + state[i] + key[i % len(key)]) % 256
        state[i], state[j] = state[j], state[i]
    i = j = 0
    for byte in data:
        i = (i + 1) % 256
        j = (j + state[i]) % 256
        state[i], state[j] = state[j], state[i]
        out.append(byte ^ state[(state[i] + state[j]) % 256])
    return bytes(out)


class Lock:
    """The oldest standard encryption: enough to test a password, and short."""

    def __init__(self, user, owner, scheme="Standard", permissions=-44):  # no changes
        user, owner = ((word.encode() + PADDING)[:32] for word in (user, owner))
        self.id = hashlib.md5(b"sample").digest()
        self.owner = rc4(hashlib.md5(owner).digest()[:5], user)
        self.key = hashlib.md5(user + self.owner + permissions.to_bytes(4, "little", signed=True) + self.id).digest()[:5]
        self.trailer = b" /ID [<%s> <%s>] /Encrypt << /Filter /%s /V 1 /R 2 /O <%s> /U <%s> /P %d >>" % (
            self.id.hex().encode(), self.id.hex().encode(), scheme.encode(), self.owner.hex().encode(), rc4(self.key, PADDING).hex().encode(), permissions)

    def apply(self, number, data):
        return rc4(hashlib.md5(self.key + number.to_bytes(3, "little") + bytes(2)).digest()[:10], data)


class Pdf:
    def __init__(self, lock=None):
        self.objects, self.lock = [], lock

    def add(self, body):
        self.objects.append(body if isinstance(body, bytes) else body.encode("latin-1"))
        return len(self.objects)

    def stream(self, data, extra=""):
        packed = zlib.compress(data)
        if self.lock:
            packed = self.lock.apply(len(self.objects) + 1, packed)
        return self.add(b"<< /Filter /FlateDecode /Length %d %s >>\nstream\n" % (len(packed), extra.encode()) + packed + b"\nendstream")

    def font(self, file, name, text):
        data = cut(file, text)
        full = TTFont(FONTS / file)
        scale, widths, cmap = 1000 / full["head"].unitsPerEm, full["hmtx"], full.getBestCmap()
        box = " ".join(str(round(v * scale)) for v in (full["head"].xMin, full["head"].yMin, full["head"].xMax, full["head"].yMax))
        program = self.stream(data, f"/Length1 {len(data)}")
        descriptor = self.add(
            f"<< /Type /FontDescriptor /FontName /ABCDEF+{name} /Flags 32 /FontBBox [{box}] /ItalicAngle 0 /Ascent 900 "
            f"/Descent -250 /CapHeight 700 /StemV 80 /FontFile2 {program} 0 R >>")
        size = " ".join(f"{widths[cmap[c]][0] * scale:.3f}" if c in cmap and chr(c) in text else "0" for c in range(32, 127))
        return self.add(
            f"<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+{name} /FirstChar 32 /LastChar 126 /Widths [{size}] "
            f"/Encoding /WinAnsiEncoding /FontDescriptor {descriptor} 0 R >>")

    def finish(self, pages, fonts, extra="", size="612 792", catalog=""):
        tree = len(self.objects) + 2 * len(pages) + 1
        resources = "<< /Font << %s >> >>" % " ".join(f"/{name} {number} 0 R" for name, number in fonts.items())
        kids = []
        for index, page in enumerate(pages):
            content = self.stream(page.encode("latin-1"))
            more = extra if isinstance(extra, str) else extra[index]
            kids.append(self.add(f"<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 {size}] {more} /Resources {resources} /Contents {content} 0 R >>"))
        self.add(f"<< /Type /Pages /Count {len(kids)} /Kids [{' '.join(f'{kid} 0 R' for kid in kids)}] >>")
        root = self.add(f"<< /Type /Catalog /Pages {tree} 0 R {catalog} >>")
        out, offsets = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n"), []
        for number, body in enumerate(self.objects, 1):
            offsets.append(len(out))
            out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
        start = len(out)
        out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(offsets) + 1)
        out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
        out += b"trailer\n<< /Size %d /Root %d 0 R%s >>\nstartxref\n%d\n%%%%EOF\n" % (
            len(offsets) + 1, root, self.lock.trailer if self.lock else b"", start)
        return bytes(out)


def text(font, size, x, y, words):
    return f"BT /{font} {size} Tf {x} {y} Td ({words}) Tj ET\n"


LINES = ["Invoice total 120", "Due within thirty days", "Thank you for reading"]


def letter(extra="", name="InstrumentSans-Regular", lock=None, drawing="", size="612 792", catalog=""):
    pdf = Pdf(lock)
    fonts = {"F1": pdf.font("InstrumentSans-Regular.ttf", name, "".join(LINES) + "345"), "F2": pdf.font("InstrumentSerif-Regular.ttf", "InstrumentSerif-Regular", "Statement")}
    page = drawing + "0 g\n" + text("F2", 30, 72, 700, "Statement")
    page += "".join(text("F1", 14, 72, 640 - 40 * i, line) for i, line in enumerate(LINES))
    return pdf.finish([page], fonts, extra, size, catalog)


def long(count, lock=None):
    pdf = Pdf(lock)
    fonts = {"F1": pdf.font("InstrumentSans-Regular.ttf", "InstrumentSans-Regular", "".join(WORDS) + "P0123456789")}
    pages = []
    for number in range(1, count + 1):
        page = text("F1", 18, 72, 730, f"Page {number}")
        for row in range(42):
            page += text("F1", 11, 72, 700 - 15 * row, " ".join(WORDS[(number * 7 + row * 5 + i) % len(WORDS)] for i in range(14)))
        pages.append(page)
    return pdf.finish(pages, fonts)


out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
(out / "letter.pdf").write_bytes(letter())
(out / "rotated.pdf").write_bytes(letter("/Rotate 90 /CropBox [36 36 576 756]"))
# Something to run into, to the right of the first line.
(out / "obstacle.pdf").write_bytes(letter(drawing="0.9 0.6 0.6 rg 200 630 60 30 re f\n"))
for name, size in {"tall": "1 1" + "0" * 20 + ".0", "wide": "1" + "0" * 20 + ".0 1", "thin": "0." + "0" * 17 + "1 792",
                   "huge": f"1{'0' * 32}.0 1{'0' * 32}.0", "long": "20 14000"}.items():
    (out / f"size-{name}.pdf").write_bytes(letter(size=size))
(out / "few-letters.ttf").write_bytes(cut("InstrumentSans-Regular.ttf", "Invoice total"))
# The same file under a name that no font has.
(out / "unknown-font.pdf").write_bytes(letter(name="Nowhere-Regular"))
(out / "locked.pdf").write_bytes(letter(lock=Lock("open sesame", "owner")))
(out / "restricted.pdf").write_bytes(letter(lock=Lock("", "owner")))
(out / "restricted-empty.pdf").write_bytes(letter(lock=Lock("", "")))
# Signed, and its index is in the wrong place.
SIGNED = "/AcroForm << /SigFlags 3 /Fields [<< /FT /Sig /V << /Type /Sig /Filter /Adobe.PPKLite /ByteRange [0 1 2 3] /Contents <00> >> >>] >>"
(out / "restricted-signed.pdf").write_bytes(letter(lock=Lock("", "owner"), catalog=SIGNED).replace(b"startxref\n", b"startxref\n9"))
# Comments are all that the author allows.
(out / "comments-only.pdf").write_bytes(letter(lock=Lock("", "owner", permissions=-12)))


def signed(extra=""):
    """The signature covers the whole file, but nobody has really signed it."""
    blank = b"/ByteRange [0 1111111111 2222222222 3333333333]"
    data = letter(catalog=f"/AcroForm << /SigFlags 3 /Fields [<< /FT /Sig /T (Signature) /V << /Type /Sig /Filter /Adobe.PPKLite "
                          f"{blank.decode()} /Contents <{'00' * 64}> {extra} >> >>] >>")
    start = data.index(b"<" + b"00" * 64)
    end = start + 130
    return data.replace(blank, b"/ByteRange [0 %010d %010d %010d]" % (start, end, len(data) - end))


(out / "signed.pdf").write_bytes(signed())
# Certified: nothing but filling in its form is allowed.
(out / "certified.pdf").write_bytes(signed("/Reference [<< /Type /SigRef /TransformMethod /DocMDP /TransformParams << /Type /TransformParams /P 2 /V /1.2 >> >>]"))


def commented():
    """Three pages. The second has a comment by another program, with its window and an answer."""
    pdf = Pdf()
    fonts = {"F1": pdf.font("InstrumentSans-Regular.ttf", "InstrumentSans-Regular", "Page 0123456789")}
    first = len(pdf.objects) + 1
    page = first + 2 + 4  # after these three, and the first page and its content
    pdf.add(f"<< /Type /Annot /Subtype /Square /Rect [100 500 200 560] /C [1 0 0] /BS << /W 2 >> /F 4 /P {page} 0 R /NM (theirs) /T (Kim) "
            f"/Contents (A secret remark) /Popup {first + 1} 0 R >>")
    pdf.add(f"<< /Type /Annot /Subtype /Popup /Rect [300 500 500 600] /Parent {first} 0 R /P {page} 0 R >>")
    pdf.add(f"<< /Type /Annot /Subtype /Text /Rect [100 560 120 580] /F 4 /P {page} 0 R /NM (answer) /T (Lee) /Contents (A secret answer) /IRT {first} 0 R >>")
    annotations = " ".join(f"{first + i} 0 R" for i in range(3))
    return pdf.finish([text("F1", 18, 72, 730, f"Page {i + 1}") for i in range(3)], fonts, ["", f"/Annots [{annotations}]", ""])


(out / "commented.pdf").write_bytes(commented())
(out / "certificate.pdf").write_bytes(letter(lock=Lock("", "owner", "Adobe.PubSec")))
(out / "locked-long.pdf").write_bytes(long(40, Lock("open sesame", "owner")))
(out / "hundred-pages.pdf").write_bytes(long(100))
