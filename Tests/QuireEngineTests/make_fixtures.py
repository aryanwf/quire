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


def form(extra="", lock=None, script=False, adobe=False, signature=None):
    """Two pages with every kind of field. The font of "person.city" has few letters."""
    pdf = Pdf(lock)
    sans = pdf.font("InstrumentSans-Regular.ttf", "InstrumentSans-Regular", "".join(sorted(set(
        "First name City Reference number Country Languages Notes I agree Small Large Member code Locked Secret Berlin Paris"))))
    helvetica = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    look = {on: pdf.stream(b"0 0 12 12 re S" + (b" 3 3 6 6 re f" if on else b""), "/Type /XObject /Subtype /Form /BBox [0 0 12 12]") for on in (True, False)}
    first, second, top = [], [], []

    def write(words):  # encrypted files hold their strings encrypted, too
        words = words.encode("latin-1")
        return "<%s>" % (lock.apply(len(pdf.objects) + 1, words) if lock else words).hex()

    def field(body, box, name=None, to=None, listed=True, font="Helv"):
        x, y, width, height = box
        title = f"/T {write(name)}" if name else ""
        number = pdf.add(f"<< /Type /Annot /Subtype /Widget /F 4 /Rect [{x} {y} {x + width} {y + height}] {title} /DA {write(f'/{font} 12 Tf 0 g')} {body} >>")
        (first if to is None else to).append(number)
        if listed:
            top.append(number)
        return number

    def switch(state, is_on=False):
        return f"/AP << /N << /{state} {look[True]} 0 R /Off {look[False]} 0 R >> >> /AS /{state if is_on else 'Off'}"

    person = len(pdf.objects) + 3
    action = f"/AA << /K << /S /JavaScript /JS {write('AFNumber_Keystroke(2)')} >> >>" if script else ""
    a = field(f"/FT /Tx /Parent {person} 0 R /Ff 2 {action}", (150, 690, 200, 20), "first", listed=False)
    b = field(f"/FT /Tx /Parent {person} 0 R", (150, 660, 200, 20), "city", listed=False, font="Sans")
    top.append(pdf.add(f"<< /T {write('person')} /Kids [{a} 0 R {b} 0 R] >>"))
    field("/FT /Tx /Ff 16777216 /MaxLen 9", (150, 630, 180, 20), "f1_3[0]")
    field(f"/FT /Btn {switch('Yes')}", (72, 600, 12, 12), "c1_1[0]")
    size = len(pdf.objects) + 3
    a = field(f"/Parent {size} 0 R {switch('small', True)}", (72, 570, 12, 12), listed=False)
    b = field(f"/Parent {size} 0 R {switch('large')}", (172, 570, 12, 12), listed=False)
    top.append(pdf.add(f"<< /FT /Btn /Ff 49152 /T {write('size')} /V /small /Kids [{a} 0 R {b} 0 R] >>"))
    options = lambda *pairs: "/Opt [%s]" % " ".join(f"[{write(code)} {write(word)}]" for code, word in pairs)
    field(f"/FT /Ch /Ff 131072 {options(('de', 'Germany'), ('fr', 'France'), ('es', 'Spain'))} /V {write('fr')}", (150, 530, 120, 20), "country")
    field(f"/FT /Ch /Ff 2097152 {options(('a', 'English'), ('b', 'French'), ('c', 'German'))}", (150, 460, 120, 50), "languages")
    field("/FT /Tx /Ff 4096", (150, 380, 250, 60), "notes")
    field(f"/FT /Tx /Ff 1 /V {write('fixed')}", (150, 340, 100, 20), "locked")
    field("/FT /Tx /Ff 8192", (150, 310, 100, 20), "secret")
    field("/FT /Tx", (200, 690, 200, 20), "reference", to=second)
    names = ["First name", "City", "Member code"]
    page = "0 g\n" + "".join(text("F1", 12, 72, 695 - 30 * i, name) for i, name in enumerate(names))
    page += text("F1", 12, 90, 602, "I agree") + text("F1", 12, 90, 572, "Small") + text("F1", 12, 190, 572, "Large")
    page += "".join(text("F1", 12, 72, y, name) for name, y in (("Country", 535), ("Languages", 497), ("Notes", 425), ("Locked", 345), ("Secret", 315)))
    more = ""
    if adobe:
        more += f"/XFA {pdf.stream(b'<xdp/>')} 0 R "
    if signature is not None:
        more += "/SigFlags 3 "
        top.append(pdf.add(f"<< /FT /Sig /T (Signature) /V << /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached "
                           f"/ByteRange [0 1111111111 2222222222 3333333333] /Contents <{'00' * 64}> {signature} >> >>"))
    refs = lambda numbers: " ".join(f"{number} 0 R" for number in numbers)
    catalog = f"/AcroForm << /Fields [{refs(top)}] /DR << /Font << /Helv {helvetica} 0 R /Sans {sans} 0 R >> >> {more} >>"
    data = pdf.finish([page, "0 g\n" + text("F1", 12, 72, 695, "Reference number")], {"F1": sans},
                      [f"/Annots [{refs(first)}] {extra}", f"/Annots [{refs(second)}]"], catalog=catalog)
    if signature is None:
        return data
    # It covers the whole file, but nobody has really signed it.
    start = data.index(b"<" + b"00" * 64)
    end = start + 130
    return data.replace(b"1111111111 2222222222 3333333333", b"%-10d %-10d %-10d" % (start, end, len(data) - end))


RULE = "/Reference [<< /Type /SigRef /TransformMethod /DocMDP /TransformParams << /Type /TransformParams /P %d /V /1.2 >> >>]"
(out / "form.pdf").write_bytes(form())
(out / "form-script.pdf").write_bytes(form(script=True, adobe=True))
# The author allows nothing but comments and filling in.
(out / "form-fill-only.pdf").write_bytes(form(lock=Lock("", "owner", permissions=-12)))
(out / "form-forbidden.pdf").write_bytes(form(lock=Lock("", "owner")))
(out / "form-signed.pdf").write_bytes(form(signature=RULE % 2))
(out / "form-certified.pdf").write_bytes(form(signature=RULE % 1))
