#!/usr/bin/env python3
"""Write a small library of made-up PDFs for screenshots: varied covers, sizes, lengths and problems.

Usage: sample_library.py <folder> [protected | editing | forms]

With "protected" it writes only files that are signed, restricted or locked, apart from the library. With "editing" only
documents that are hard to edit: a font that lacks letters, turned and tiny text, something in the way, a picture. With "forms" only forms to fill in.

Everything is generated here: the texts are invented and the drawings are plain shapes. Fonts come from the app.
"""

import hashlib
import math
import random
import re
import struct
import sys
import zlib
from pathlib import Path

FONTS = Path(__file__).resolve().parents[2] / "Quire/Resources/Fonts"
LETTER, A4 = (612, 792), (595, 842)


class Font:
    """A TrueType font, embedded whole, with the widths of the letters in WinAnsi.

    With `letters` only those keep their outlines, and the font gets another name and smaller letters, so that it is a
    font nobody has."""

    def __init__(self, name, letters=None, alias=None):
        self.name = alias or name
        self.data = (FONTS / f"{name}.ttf").read_bytes()
        self.read()
        if letters:
            self.cut({self.glyph_of[ord(letter)] for letter in letters})
            self.read()

    def cut(self, kept):
        table = {tag: self.data[at:at + size] for tag, (at, size) in self.table.items()}
        long = struct.unpack(">h", table["head"][50:52])[0]
        count = struct.unpack(">H", table["maxp"][4:6])[0]
        places = struct.unpack(f">{count + 1}{'L' if long else 'H'}", table["loca"][:(count + 1) * (4 if long else 2)])
        outline = lambda glyph: table["glyf"][places[glyph] * (1 if long else 2):places[glyph + 1] * (1 if long else 2)]
        waiting = [0, *kept]
        while waiting:
            data = outline(waiting.pop())
            at, more = 10, len(data) > 10 and struct.unpack(">h", data[:2])[0] < 0
            while more:
                flags, part = struct.unpack(">HH", data[at:at + 4])
                if part not in kept:
                    kept.add(part)
                    waiting.append(part)
                at += 4 + (4 if flags & 1 else 2) + (2 if flags & 8 else 4 if flags & 0x40 else 8 if flags & 0x80 else 0)
                more = flags & 0x20
        shapes, starts = b"", [0]
        for glyph in range(count):
            shape = outline(glyph) if glyph == 0 or glyph in kept else b""
            shapes += shape + bytes(-len(shape) % 4)
            starts.append(len(shapes))
        table["glyf"], table["loca"] = shapes, struct.pack(f">{count + 1}L", *starts)
        size = struct.unpack(">H", table["head"][18:20])[0]
        table["head"] = table["head"][:18] + struct.pack(">H", size * 11 // 10) + table["head"][20:50] + b"\0\1" + table["head"][52:]
        head, body = self.data[:12], b""
        for tag in sorted(table):
            head += struct.pack(">4sLLL", tag.encode(), 0, 12 + 16 * len(table) + len(body), len(table[tag]))
            body += table[tag] + bytes(-len(table[tag]) % 4)
        self.data = head + body

    def read(self):
        count = struct.unpack(">H", self.data[4:6])[0]
        tables, self.table = {}, {}
        for index in range(count):
            tag, _, offset, size = struct.unpack(">4sLLL", self.data[12 + 16 * index:28 + 16 * index])
            tables[tag.decode()] = offset
            self.table[tag.decode()] = (offset, size)
        u16 = lambda at: struct.unpack(">H", self.data[at:at + 2])[0]
        i16 = lambda at: struct.unpack(">h", self.data[at:at + 2])[0]
        self.scale = 1000 / u16(tables["head"] + 18)
        self.ascent, self.descent = (round(i16(tables["hhea"] + at) * self.scale) for at in (4, 6))
        metrics, glyph_of = u16(tables["hhea"] + 34), {}
        cmap = tables["cmap"]
        for index in range(u16(cmap + 2)):
            at = cmap + struct.unpack(">L", self.data[cmap + 8 + 8 * index:cmap + 12 + 8 * index])[0]
            if u16(at) != 4:
                continue
            segments = u16(at + 6) // 2
            for segment in range(segments):
                end, start = u16(at + 14 + 2 * segment), u16(at + 16 + 2 * (segments + segment))
                delta, place = u16(at + 16 + 2 * (2 * segments + segment)), at + 16 + 2 * (3 * segments + segment)
                for code in range(start, min(end, 0xFFFE) + 1):
                    glyph = code if u16(place) == 0 else u16(place + u16(place) + 2 * (code - start))
                    glyph_of[code] = (glyph + delta) & 0xFFFF if glyph else 0
        self.glyph_of = glyph_of
        self.widths = []
        for byte in range(32, 256):
            glyph = glyph_of.get(ord(bytes([byte]).decode("cp1252", "replace")), 0)
            self.widths.append(round(u16(tables["hmtx"] + 4 * min(glyph, metrics - 1)) * self.scale))

    def width(self, text, size):
        return sum(self.widths[byte - 32] for byte in text.encode("cp1252")) * size / 1000


SERIF, ITALIC, SANS, BOLD = (Font(f"Instrument{name}") for name in ("Serif-Regular", "Serif-Italic", "Sans-Regular", "Sans-SemiBold"))
ALL_FONTS = {"S": SERIF, "I": ITALIC, "N": SANS, "B": BOLD}


class Page:
    def __init__(self, size=LETTER, extra=""):
        self.width, self.height = size
        self.extra, self.parts = extra, []
        # Annotations as dictionaries. "{0}" stands for a reference to the first one of the page.
        self.annotations = []

    def text(self, x, y, text, font="S", size=12, color=(0.09, 0.08, 0.06), align="left"):
        """y is measured from the top."""
        width = ALL_FONTS[font].width(text, size)
        x -= {"left": 0, "center": width / 2, "right": width}[align]
        escaped = text.encode("cp1252").replace(b"\\", b"\\\\").replace(b"(", b"\\(").replace(b")", b"\\)")
        self.parts.append(b"BT /%s %g Tf %g %g %g rg %.2f %.2f Td (%s) Tj ET" % (font.encode(), size, *color, x, self.height - y, escaped))

    def rect(self, x, y, width, height, color):
        self.parts.append(b"%g %g %g rg %g %g %g %g re f" % (*color, x, self.height - y - height, width, height))

    def line(self, points, color=(0.09, 0.08, 0.06), width=0.6, close=False, fill=None):
        path = b" ".join(b"%.2f %.2f %s" % (x, self.height - y, b"l" if index else b"m") for index, (x, y) in enumerate(points))
        paint = (b"%g %g %g rg " % fill if fill else b"") + b"%g %g %g RG %g w " % (*color, width)
        self.parts.append(paint + path + (b" b" if fill else b" s" if close else b" S"))

    def circle(self, x, y, radius, fill):
        points = [(x + radius * math.cos(a * math.pi / 60), y + radius * math.sin(a * math.pi / 60)) for a in range(120)]
        self.line(points, color=fill, width=0.1, close=True, fill=fill)

    def paragraph(self, x, y, width, text, font="S", size=12, leading=1.45, color=(0.09, 0.08, 0.06), indent=0):
        line, left = "", indent
        for word in text.split():
            if line and ALL_FONTS[font].width(f"{line} {word}", size) > width - left:
                self.text(x + left, y, line, font, size, color)
                y, line, left = y + size * leading, word, 0
            else:
                line = f"{line} {word}".strip()
        self.text(x + left, y, line, font, size, color)
        return y + size * leading


def write(path, pages, outline=(), password=None, owner=None, permissions=-4, scheme="Standard", is_signed=False, form=None, xfa=False):
    """An owner password alone makes a file that opens freely and can't be changed.

    `form` has the bodies of fields with several places, by name: "{name}" in an annotation stands for a reference to one.
    `is_signed` can be the number of what a signature still allows: 1 is nothing, 2 is filling in a form."""
    objects = [None, None]

    def add(body):
        objects.append(body)
        return len(objects)

    def stream(data, extra=""):
        packed = zlib.compress(data)
        return (f"<< /Length {len(packed)} /Filter /FlateDecode {extra} >>\nstream\n".encode(), packed, b"\nendstream")

    fonts = ""
    for key, font in ALL_FONTS.items():
        file = add(stream(font.data, f"/Length1 {len(font.data)}"))
        descriptor = add(f"<< /Type /FontDescriptor /FontName /{font.name} /Flags 32 /FontBBox [-200 -300 1200 1000] /ItalicAngle 0 "
                         f"/Ascent {font.ascent} /Descent {font.descent} /CapHeight 700 /StemV 80 /FontFile2 {file} 0 R >>")
        number = add(f"<< /Type /Font /Subtype /TrueType /BaseFont /{font.name} /Encoding /WinAnsiEncoding /FirstChar 32 /LastChar 255 "
                     f"/Widths [{' '.join(map(str, font.widths))}] /FontDescriptor {descriptor} 0 R >>")
        fonts += f"/{key} {number} 0 R "
    resources = add(f"<< /Font << {fonts}>> >>")
    kids, fields, groups, looks = [], [], {}, {}
    if form is not None:
        groups = {name: (add(""), []) for name in form}
        box, tick = b"0.3 0.28 0.25 RG 0.8 w 0.4 0.4 13.2 13.2 re S", b" 1.4 w 3.5 7 m 6 4 l 10.5 10.5 l S"
        for name, drawing in (("on", box + tick), ("off", box)):
            looks[name] = add(stream(drawing, "/Type /XObject /Subtype /Form /BBox [0 0 14 14]"))
    for page in pages:
        content = add(stream(b"\n".join(page.parts)))
        notes = []
        for annotation in page.annotations:
            for name, number in looks.items():
                annotation = annotation.replace("{%s}" % name, f"{number} 0 R")
            group = next((name for name in groups if "{%s}" % name in annotation), None)
            if group:
                annotation = annotation.replace("{%s}" % group, f"{groups[group][0]} 0 R")
            if "/Widget" in annotation:
                (groups[group][1] if group else fields).append(f"{len(objects) + 1} 0 R")
            notes.append(f"{add(annotation.format(*notes) if '{0}' in annotation else annotation)} 0 R")
        annots = f"/Annots [{' '.join(notes)}]" if notes else ""
        kids.append(add(f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {page.width} {page.height}] {page.extra} {annots} "
                        f"/Contents {content} 0 R /Resources {resources} 0 R >>"))
    objects[1] = f"<< /Type /Pages /Count {len(kids)} /Kids [{' '.join(f'{kid} 0 R' for kid in kids)}] >>"
    links = ""
    if outline:
        root = len(objects) + 1
        objects.append(f"<< /Type /Outlines /First {root + 1} 0 R /Last {root + len(outline)} 0 R /Count {len(outline)} >>")
        for index, (title, page) in enumerate(outline):
            around = (f"/Prev {root + index} 0 R " if index else "") + (f"/Next {root + index + 2} 0 R " if index + 1 < len(outline) else "")
            objects.append(f"<< /Title ({title}) /Parent {root} 0 R {around}/Dest [{kids[page]} 0 R /Fit] >>")
        links = f"/Outlines {root} 0 R"
    acro = ""
    if form is not None:
        for name, (number, places) in groups.items():
            objects[number - 1] = f"<< {form[name]} /Kids [{' '.join(places)}] >>"
            fields.append(f"{number} 0 R")
        plain = add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
        acro = f"/DR << /Font << /Helv {plain} 0 R >> >> /DA (/Helv 11 Tf 0 g)"
    if xfa:
        acro += f" /XFA {add(stream(b'<xdp/>'))} 0 R"
    if is_signed:
        # Only the outside of a signature, which is enough to be told about it. Without a password its range fits the file.
        number = add(f"<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 {'1' * 10} {'2' * 10} {'3' * 10}] /Contents <{'00' * 64}> "
                     f"/Reference [<< /Type /SigRef /TransformMethod /DocMDP /TransformParams << /Type /TransformParams /P {2 if is_signed is True else is_signed} /V /1.2 >> >>] >>")
        field = add(f"<< /FT /Sig /T (Signature) /V {number} 0 R >>")
        fields.append(f"{field} 0 R")
        acro += " /SigFlags 3"
        links += f" /Perms << /DocMDP {number} 0 R >>"
    if fields or xfa:
        links += f" /AcroForm << /Fields [{' '.join(fields)}] {acro} >>"
    objects[0] = f"<< /Type /Catalog /Pages 2 0 R {links} >>"

    identity, key, encrypt = hashlib.md5(path.name.encode()).digest(), None, ""
    if password or owner:
        # The oldest standard protection: 40-bit RC4. It is only there to make a file that needs a password.
        padding = bytes.fromhex("28BF4E5E4E758A4164004E56FFFA01082E2E00B6D0683E802F0CA9FE6453697A")
        padded = ((password or "").encode() + padding)[:32]
        locked = rc4(hashlib.md5(((owner or password).encode() + padding)[:32]).digest()[:5], padded)
        key = hashlib.md5(padded + locked + struct.pack("<i", permissions) + identity).digest()[:5]
        encrypt = f"/Encrypt << /Filter /{scheme} /V 1 /R 2 /P {permissions} /O <{locked.hex()}> /U <{rc4(key, padding).hex()}> >>"

    out, offsets = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n"), []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        if isinstance(body, tuple):
            head, data, tail = body
            if key:
                data = rc4(hashlib.md5(key + struct.pack("<I", number)[:3] + b"\0\0").digest()[:10], data)
            body = head + data + tail
        else:
            if key and form is not None:
                secret = hashlib.md5(key + struct.pack("<I", number)[:3] + b"\0\0").digest()[:10]
                body = re.sub(r"\(([^()]*)\)", lambda found: f"<{rc4(secret, found[1].encode('cp1252')).hex()}>", body)
            body = body.encode("cp1252")
        out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    start = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1) + b"".join(b"%010d 00000 n \n" % at for at in offsets)
    out += f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R /ID [<{identity.hex()}> <{identity.hex()}>] {encrypt} >>\nstartxref\n{start}\n%%EOF\n".encode()
    if is_signed and not key:
        begin = out.index(b"/Contents <00") + len("/Contents ")
        end = out.index(b">", begin) + 1
        for mark, value in ((b"1" * 10, begin), (b"2" * 10, end), (b"3" * 10, len(out) - end)):
            out[:] = out.replace(mark, b"%010d" % value, 1)
    path.write_bytes(out)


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


SENTENCES = """The garden was older than the house, and it kept its own hours.
At nine the gate was locked, though nobody could say who had the key.
She carried the lamp low, so that the moths would not find it.
Somewhere beyond the yew hedge, water was running over stone.
He had written the names of the roses on slips of paper, and the rain had taken most of them.
There is a kind of quiet that only comes after a long conversation.
The path bent twice before it reached the glasshouse.
In the morning the footprints were still there, filled with frost.
Nobody in the village spoke of the garden before the harvest was in.
She counted the windows again and came to a different number.
The old map showed a pond where the orchard now stood.
It was not the dark that troubled him, but how well he could see in it.
A single bell rang across the valley and was not answered.
They sat on the low wall and shared the last of the bread.
By the end of October the lanterns were lit before tea.
The letter had been folded so often that it opened by itself.""".split("\n")

INK, CREAM = (0.09, 0.08, 0.06), (0.96, 0.94, 0.89)


def prose(rng, count):
    return " ".join(rng.sample(SENTENCES, count))


def novel(folder):
    rng = random.Random(4)
    green, moon = (0.10, 0.17, 0.15), (0.93, 0.88, 0.74)
    size = (432, 648)
    cover = Page(size)
    cover.rect(0, 0, *size, green)
    cover.circle(300, 210, 74, moon)
    cover.circle(272, 196, 70, green)
    for index in range(26):
        x, height = 10 + index * 17, 70 + 46 * abs(math.sin(index * 1.7)) + 30 * math.sin(index / 4)
        cover.line([(x, size[1]), (x + rng.uniform(-9, 9), size[1] - height)], color=(0.24, 0.36, 0.30), width=2.2)
        cover.circle(x + rng.uniform(-7, 7), size[1] - height, rng.uniform(3, 7), (0.36, 0.49, 0.40))
    cover.text(36, 84, "The Night", "S", 56, CREAM)
    cover.text(36, 136, "Garden", "S", 56, CREAM)
    cover.text(36, 172, "a novel", "I", 20, moon)
    cover.text(36, 430, "Ada Merrin", "N", 13, CREAM)
    pages, outline = [cover], []
    chapters = ["The Gate", "Names of the Roses", "Glass", "Frost", "The Old Map", "Lanterns", "What the Bell Said"]
    while len(pages) < 84:
        page = Page(size)
        number, y = len(pages) + 1, 78
        if number % 12 == 3:
            title = chapters[number // 12]
            outline.append((title, number - 1))
            page.text(216, 150, str(number // 12 + 1), "I", 22, (0.43, 0.12, 0.16), "center")
            page.text(216, 190, title, "S", 32, INK, "center")
            y = 262
        else:
            page.text(216, 44, "THE NIGHT GARDEN", "N", 7.5, (0.4, 0.38, 0.34), "center")
        while y < 530:
            y = page.paragraph(54, y, 324, prose(rng, rng.randint(3, 5)), "S", 14, 1.42, INK, indent=16)
        page.text(216, 616, str(number), "S", 12, INK, "center")
        pages.append(page)
    write(folder / "The Night Garden.pdf", pages, outline)


def lease(folder):
    heads = ["Parties", "The Property", "Term", "Rent", "Deposit", "Use of the Property", "Repairs", "Notices", "Ending the Agreement", "Signatures"]
    clauses = [
        "The tenant shall pay the rent on the first day of every month, by bank transfer, without deduction.",
        "The landlord shall keep the structure and the outside of the property in good repair.",
        "Either party may end this agreement by giving two months' notice in writing.",
        "The deposit is held by an independent scheme and is returned within ten days of the end of the term.",
        "The tenant shall not make changes to the property without the landlord's written consent.",
        "A notice is valid when it is delivered by hand or sent by registered post to the address given above.",
        "If any part of this agreement cannot be enforced, the remaining parts stay in force.",
    ]
    rng, pages, number = random.Random(2), [], 0
    for index in range(12):
        page = Page(A4)
        y = 90
        if index == 0:
            page.text(72, 120, "Residential Lease", "S", 38)
            page.text(72, 150, "14 Alder Street, second floor", "I", 19, (0.35, 0.33, 0.29))
            page.line([(72, 176), (523, 176)])
            y = page.paragraph(72, 210, 451, "This agreement is made on 4 March 2026 between Harriet Cole (the landlord) and Jonas Weber (the tenant).", "N", 11.5, 1.6) + 18
        while y < 640:
            number += 1
            page.text(72, y, f"{number}.  {heads[(number - 1) % len(heads)]}", "B", 12.5)
            y += 22
            for part in range(2):
                page.text(72, y, f"{number}.{part + 1}", "N", 11)
                y = page.paragraph(104, y, 419, " ".join(rng.sample(clauses, 2)), "N", 11, 1.6) + 8
            y += 12
        page.text(523, 800, f"Page {index + 1} of 12", "N", 9, (0.4, 0.38, 0.34), "right")
        pages.append(page)
    write(folder / "Lease, 14 Alder Street.pdf", pages)


def invoice(folder):
    page = Page(A4)
    page.text(56, 92, "Invoice", "S", 54)
    page.text(539, 78, "Halden & Pike", "B", 12, INK, "right")
    page.text(539, 95, "Bookbinders", "N", 10.5, (0.35, 0.33, 0.29), "right")
    for index, (label, value) in enumerate([("Number", "2041"), ("Date", "18 November 2026"), ("Due", "18 December 2026"), ("For", "Maren Lindqvist")]):
        page.text(56, 160 + index * 20, label, "N", 11, (0.4, 0.38, 0.34))
        page.text(140, 160 + index * 20, value, "N", 11)
    rows = [("Rebinding, quarter leather", "2", "180.00"), ("Hand-marbled endpapers", "4", "36.00"), ("Gold tooling on the spine", "2", "64.50"), ("Slipcase, cloth", "1", "92.00")]
    page.line([(56, 276), (539, 276)], width=1)
    total = 0
    for index, (name, count, price) in enumerate(rows):
        y, amount = 302 + index * 34, int(count) * float(price)
        total += amount
        page.text(56, y, name, "N", 12)
        page.text(360, y, count, "N", 12, INK, "right")
        page.text(450, y, price, "N", 12, INK, "right")
        page.text(539, y, f"{amount:.2f}", "N", 12, INK, "right")
        page.line([(56, y + 14), (539, y + 14)], (0.8, 0.78, 0.73))
    page.text(56, 470, "Total", "S", 26)
    page.text(539, 470, f"€ {total:.2f}", "S", 26, INK, "right")
    page.paragraph(56, 730, 300, "Please pay within thirty days. Thank you for trusting us with your books.", "I", 14)
    write(folder / "Invoice 2041.pdf", [page])


def paper(folder):
    rng, pages = random.Random(8), []
    for index in range(18):
        page = Page(LETTER)
        tops = [72, 72]
        if index == 0:
            page.text(306, 92, "Tides on a Shallow Shelf", "S", 30, INK, "center")
            page.text(306, 118, "I. Okafor and R. Saelid", "I", 15, INK, "center")
            page.paragraph(126, 152, 360, "Abstract. " + prose(rng, 4), "S", 11.5)
            tops = [250, 250]
        if index % 3 == 0:
            base = tops[1] + 150
            page.line([(324, tops[1]), (324, base), (558, base)])
            for phase, color in ((0, (0.43, 0.12, 0.16)), (1.1, (0.35, 0.40, 0.46))):
                page.line([(324 + t * 2.3, base - 74 - 52 * math.sin(t / 9 + phase) * math.cos(t / 31)) for t in range(101)], color, 1.3)
            page.text(324, base + 18, f"Figure {index // 3 + 1}. Height of the water over one day.", "I", 11)
            tops[1] = base + 42
        for column, x in enumerate((54, 324)):
            y = tops[column]
            while y < 650:
                y = page.paragraph(x, y, 234, prose(rng, 3), "S", 11.5, 1.35, INK, indent=10) + 3
        page.text(306, 760, str(index + 1), "S", 11, INK, "center")
        pages.append(page)
    write(folder / "Tides on a Shallow Shelf.pdf", pages)


def plan(folder):
    page = Page((2384, 1684))
    wall = lambda points, width=14: page.line(points, INK, width)
    wall([(300, 260), (1900, 260), (1900, 1300), (300, 1300), (300, 248)])
    for points in ([(300, 760), (820, 760)], [(960, 760), (1240, 760)], [(1240, 260), (1240, 620)], [(1240, 760), (1240, 1300)], [(1380, 860), (1900, 860)]):
        wall(points)
    for x, y, name, area in ((700, 520, "Library", "42.1 sq m"), (1560, 560, "Kitchen", "31.4 sq m"), (740, 1050, "Studio", "44.8 sq m"), (1570, 1100, "Bedroom", "24.9 sq m")):
        page.text(x, y, name, "S", 60, INK, "center")
        page.text(x, y + 46, area, "N", 26, (0.35, 0.33, 0.29), "center")
    for index in range(17):
        page.line([(300 + index * 100, 1400), (300 + index * 100, 1420)], width=2)
        page.text(300 + index * 100, 1450, str(index), "N", 16, INK, "center")
    page.line([(300, 1400), (1900, 1400)], width=2)
    page.text(2300, 1600, "Second floor, 1:50", "S", 48, INK, "right")
    write(folder / "Floor Plan.pdf", [page])


def atlas(folder):
    rng, sea, pages, outline = random.Random(11), (0.82, 0.87, 0.87), [], []
    regions = ["Northern Waters", "The Shallow Sea", "Trade Winds", "The Long Archipelago", "Southern Ice"]
    for index in range(1000):
        page = Page((540, 720))
        radius = [rng.uniform(0.7, 1.15) for _ in range(9)]
        centre, size = ((270, 330), 150) if index == 0 else ((270, 250), 120)
        points = []
        for step in range(180):
            angle = step / 180 * 2 * math.pi
            place = step / 20
            near, part = int(place), place % 1
            part = part * part * (3 - 2 * part)
            length = size * (radius[near] * (1 - part) + radius[(near + 1) % 9] * part)
            points.append((centre[0] + length * math.cos(angle), centre[1] + length * 0.8 * math.sin(angle)))
        if index == 0:
            page.rect(0, 0, 540, 720, sea)
        else:
            page.rect(40, 90, 460, 330, sea)
        page.line(points, (0.45, 0.42, 0.33), 1.2, True, (0.90, 0.85, 0.72))
        for ring in (0.72, 0.45):
            page.line([(centre[0] + (x - centre[0]) * ring, centre[1] + (y - centre[1]) * ring) for x, y in points], (0.66, 0.60, 0.47), 0.7, True)
        if index == 0:
            page.text(44, 84, "An Atlas of", "I", 30)
            page.text(44, 134, "Small Islands", "S", 54)
            page.text(44, 676, "One thousand plates", "N", 13)
        else:
            if index % 200 == 1:
                outline.append((regions[index // 200], index))
            page.text(40, 66, f"Island {index}", "S", 30)
            page.paragraph(40, 456, 460, prose(rng, 5), "S", 15)
            page.text(500, 690, str(index + 1), "N", 11, INK, "right")
        pages.append(page)
    write(folder / "An Atlas of Small Islands.pdf", pages, outline)


def mixed(folder):
    pages = []
    for size, extra, title in ((LETTER, "", "Upright"), ((792, 612), "", "Landscape"), (LETTER, "/Rotate 90", "Turned by 90 degrees"),
                               (LETTER, "/CropBox [36 396 576 756]", "Cropped to the upper half"), ((226, 620), "", "Receipt"), ((1684, 2384), "", "Poster")):
        page = Page(size, extra)
        scale = size[0] / 612
        page.text(72 * scale, 110 * scale, title, "S", 40 * scale)
        page.paragraph(72 * scale, 160 * scale, size[0] - 144 * scale, " ".join(SENTENCES[:5]), "N", 14 * scale)
        page.line([(40 * scale, 40 * scale), (size[0] - 40 * scale, 40 * scale), (size[0] - 40 * scale, size[1] - 40 * scale), (40 * scale, size[1] - 40 * scale)], (0.43, 0.12, 0.16), 2 * scale, True)
        pages.append(page)
    write(folder / "Mixed Pages.pdf", pages)


def problems(folder):
    page = Page(A4)
    page.text(72, 120, "Bank Statement", "S", 38)
    write(folder / "Bank Statement.pdf", [page], password="sample")
    (folder / "Old Scan.pdf").write_bytes(b"%PDF-1.4\n" + random.Random(1).randbytes(20_000))


def protected(folder):
    def page(title, words):
        page = Page(A4)
        page.text(72, 120, title, "S", 38)
        page.paragraph(72, 170, 451, words, "N", 12, 1.6)
        return page

    minutes = page("Board Minutes", "The board met on 9 June 2026. The chair opened the meeting at ten and closed it before noon.")
    write(folder / "Board Minutes.pdf", [minutes], owner="sample", permissions=-60)
    # Unlocking can be shown only once for each.
    for title in ("Deed of Gift", "Deed of Sale", "Partnership Deed"):
        write(folder / f"{title}.pdf", [page(title, "This deed is made between the parties named below, who have signed it.")], password="sample", is_signed=True)
    write(folder / "Staff Record.pdf", [page("Staff Record", "For the personnel office.")], password="sample", scheme="Adobe.PubSec")


def editing(folder):
    words = ["Dear members of the society,", "the autumn meeting is held on Friday, 9 October, at the old mill.",
             "Please bring your letters and the minutes of the last meeting.", "With kind regards,", "Ada Merrin"]
    ALL_FONTS["L"] = Font("InstrumentSerif-Regular", "".join(words) + "Society", "MerrinText")
    page = Page(A4)
    # Drawn first, so that words can run over it.
    page.rect(150, 424, 140, 24, (0.86, 0.80, 0.70))
    page.text(72, 130, "To the Garden Society", "S", 34)
    for index, line in enumerate(words):
        page.text(72, 200 + 30 * index + (20 if index > 2 else 0), line, "L", 15)
    page.text(72, 440, "Seats", "N", 13)
    page.text(112, 440, "24", "N", 13)
    page.text(198, 440, "near the stage", "N", 13)
    page.text(72, 490, "Underlined words keep their line.", "N", 13)
    page.line([(72, 494), (72 + SANS.width("Underlined words keep their line.", 13), 494)], width=0.8)
    page.text(72, 540, "Printed by the society. Not for sale. All rights with the authors.", "N", 4.5)
    page.parts.append(b"q 0.866 0.5 -0.5 0.866 330 150 cm BT /B 22 Tf 0.43 0.12 0.16 rg 0 0 Td (Save the date) Tj ET Q")
    page.parts.append(b"q 0 1 -1 0 560 300 cm BT /N 12 Tf 0.3 0.3 0.3 rg 0 0 Td (Sideways in the margin) Tj ET Q")
    picture = Page(A4)
    # A scan: grey paper with something like typed lines on it.
    rng, rows = random.Random(5), []
    for y in range(168):
        row = [0xE6 + rng.randrange(8) for _ in range(119)]
        if 24 <= y < 130 and y % 7 < 2:
            edge = 100 if y // 7 % 4 else 60
            for x in range(16, edge):
                if (x * 7 + y // 7 * 5) % 23 > 3:
                    row[x] = 0x50 + rng.randrange(60)
        rows.append(bytes(row))
    picture.parts.append(b"q 595 0 0 842 0 0 cm BI /W 119 /H 168 /BPC 8 /CS /G /F /AHx ID " + b"".join(rows).hex().encode() + b"> EI Q")
    shapes = Page(A4)
    shapes.circle(300, 400, 120, (0.43, 0.12, 0.16))
    write(folder / "Letter to the Society.pdf", [page, picture, shapes])
    reviewed = Page(A4)
    reviewed.text(72, 130, "Notes on the Lease", "S", 34)
    for index, line in enumerate(["The rent is due on the first day of the month.", "More about it is on the website.", "The deposit is returned within ten days."]):
        reviewed.text(72, 200 + 40 * index, line, "N", 14)
    box = lambda x, y, width, height: f"[{x} {842 - y - height} {x + width} {842 - y}]"
    quad = lambda x, y, width, height: f"[{x} {842 - y} {x + width} {842 - y} {x} {842 - y - height} {x + width} {842 - y - height}]"
    reviewed.annotations = [
        f"<< /Type /Annot /Subtype /Text /Rect {box(480, 184, 20, 20)} /NM (review-1) /T (Maren) /Contents (Ask about the lease) /C [1 0.85 0.4] /F 28 >>",
        f"<< /Type /Annot /Subtype /Text /Rect {box(480, 184, 20, 20)} /NM (review-2) /T (Jonas) /Contents (I did) /IRT {{0}} /F 28 >>",
        f"<< /Type /Annot /Subtype /Link /Rect {box(72, 226, 220, 20)} /Border [0 0 0] /A << /S /URI /URI (https://example.org/lease) >> >>",
        f"<< /Type /Annot /Subtype /Highlight /Rect {box(72, 226, 220, 20)} /QuadPoints {quad(72, 226, 220, 20)} /NM (review-3) /T (Maren) /C [1 1 0] /F 4 >>",
    ]
    second = Page(A4)
    second.text(72, 130, "The next page", "S", 34)
    write(folder / "Reviewed Lease.pdf", [reviewed, second])
    agreement = Page(A4)
    agreement.text(72, 120, "Agreement", "S", 38)
    agreement.text(72, 180, "The fee is 400 a year.", "N", 14)
    write(folder / "Agreement.pdf", [agreement], is_signed=True)
    del ALL_FONTS["L"]


def forms(folder):
    def widget(page, x, y, width, height, kind, name, more=""):
        """y is measured from the top."""
        title = f"/T ({name}) " if name else ""
        page.annotations.append(f"<< /Type /Annot /Subtype /Widget /F 4 /Rect [{x} {page.height - y - height} {x + width} {page.height - y}] {title}{kind} /DA (/Helv 11 Tf 0 g) {more} >>")

    def label(page, y, text, x=72):
        page.text(x, y + 14, text, "N", 11)

    def line(page, y, text, name, width=300, more=""):
        label(page, y, text)
        page.line([(170, y + 20), (170 + width, y + 20)], (0.7, 0.67, 0.6))
        widget(page, 170, y, width, 20, "/FT /Tx", name, more)

    def switch(page, x, y, text, name, state, more=""):
        widget(page, x, y, 14, 14, "" if "{" in more else "/FT /Btn", name, f"/AP << /N << /{state} {{on}} /Off {{off}} >> >> /AS /Off {more}")
        page.text(x + 20, y + 11, text, "N", 11)

    def membership():
        first, second = Page(A4), Page(A4)
        first.text(72, 100, "Membership", "S", 38)
        line(first, 130, "First name", "person.first", more="/Ff 2")
        line(first, 160, "Last name", "person.last", more="/Ff 2")
        label(first, 190, "Member code")
        for cell in range(7):
            first.line([(170 + 24 * cell, 194), (170 + 24 * cell, 210)], (0.7, 0.67, 0.6))
        widget(first, 170, 190, 144, 20, "/FT /Tx", "code", "/Ff 16777216 /MaxLen 6")
        countries = ["Denmark", "Finland", "Iceland", "Norway", "Sweden"]
        label(first, 220, "Country")
        widget(first, 170, 220, 180, 20, "/FT /Ch", "country", f"/Ff 131072 /Opt [{' '.join(f'({name})' for name in countries)}]")
        label(first, 250, "District")
        widget(first, 170, 250, 180, 20, "/FT /Ch", "district", f"/Ff 131072 /Opt [{' '.join(f'(District {number})' for number in range(1, 201))}]")
        label(first, 280, "Interests")
        widget(first, 170, 280, 180, 58, "/FT /Ch", "interests", "/Ff 2097152 /Opt [(Roses) (Bulbs) (Glasshouses) (History)]")
        switch(first, 72, 356, "I have read the rules", "rules", "Yes")
        label(first, 380, "I pay")
        switch(first, 170, 383, "Every month", "", "month", "/Parent {pays}")
        switch(first, 290, 383, "Every year", "", "year", "/Parent {pays}")
        label(first, 412, "Notes")
        widget(first, 170, 412, 350, 70, "/FT /Tx", "notes", "/Ff 4096")
        label(first, 500, "Number")
        widget(first, 170, 500, 120, 20, "/FT /Tx", "number", "/Ff 1 /V (A-17)")
        label(first, 560, "Signature")
        first.line([(170, 600), (400, 600)], (0.7, 0.67, 0.6))
        widget(first, 170, 556, 230, 44, "/FT /Sig", "signature")
        second.text(72, 100, "For the office", "S", 30)
        line(second, 130, "Reference", "reference")
        label(second, 160, "Form of address")
        widget(second, 170, 160, 180, 20, "/FT /Ch", "address", "/Ff 393216 /Opt [(Ms) (Mr)]")
        return [first, second], {"pays": "/FT /Btn /Ff 49152 /T (pays)"}

    pages, groups = membership()
    write(folder / "Membership Form.pdf", pages, form=groups)
    write(folder / "Restricted Form.pdf", pages, form=groups, owner="sample", permissions=-60)
    write(folder / "Signed Form.pdf", pages, form=groups, is_signed=1)
    adobe = Page(A4)
    adobe.paragraph(72, 120, 451, "Please wait. If this message stays, your program can't show this form.", "N", 12)
    write(folder / "Adobe Form.pdf", [adobe], xfa=True)


if __name__ == "__main__":
    target = Path(sys.argv[1])
    target.mkdir(parents=True, exist_ok=True)
    if sys.argv[2:] == ["protected"]:
        protected(target)
        sys.exit()
    if sys.argv[2:] == ["editing"]:
        editing(target)
        sys.exit()
    if sys.argv[2:] == ["forms"]:
        forms(target)
        sys.exit()
    # Opened in this order of age, oldest first.
    for order, make in enumerate((mixed, problems, plan, atlas, paper, invoice, lease, novel)):
        folder = target / str(order)
        folder.mkdir(exist_ok=True)
        make(folder)
