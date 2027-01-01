#!/usr/bin/env python3
"""Writes the synthetic PDFs and fonts used by test_engine into a directory.

NAME.pdf is the file to edit. NAME.want.pdf, where present, is the same page
typeset with the new text and the full font: what a correct edit looks like.
"""
import io
import random
import shutil
import subprocess
import sys
import zlib
from pathlib import Path

from fontTools import subset, t1Lib
from fontTools.cffLib import FDArrayIndex, FDSelect, FontDict
from fontTools.misc.psCharStrings import T1CharString
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont, newTable
from fontTools.ttLib.tables._c_m_a_p import CmapSubtable
from fontTools.ttLib.tables._g_l_y_f import Glyph

LATO = "/usr/share/fonts/truetype/lato/Lato-%s.ttf"
DEJAVU = "/usr/share/fonts/truetype/dejavu/%s.ttf"
NIMBUS = "/usr/share/fonts/opentype/urw-base35/NimbusSans-Regular.otf"
NIMBUS_T1 = "/usr/share/fonts/X11/Type1/NimbusSans-Regular.pfb"

ASCII = "".join(map(chr, range(32, 127)))
OLD, NEW = "Invoice total 120", "Invoice sum 3457"
OUT, CACHE = Path("."), {}


# ---- PDF objects -------------------------------------------------------------

class Pdf:
    def __init__(self, version="1.7"):
        self.objs, self.version, self.trailer = [], version, ""

    def add(self, body=b""):
        self.objs.append(b(body))
        return len(self.objs)

    def set(self, n, body):
        self.objs[n - 1] = b(body)

    def stream(self, data, extra=""):
        data = b(data)
        return self.add(b"<< /Length %d %s >>\nstream\n%s\nendstream" % (len(data), b(extra), data))

    def bytes(self, root):
        o = b"%%PDF-%s\n%%\xe2\xe3\xcf\xd3\n" % b(self.version)
        at = []
        for i, x in enumerate(self.objs):
            at.append(len(o))
            o += b"%d 0 obj\n%s\nendobj\n" % (i + 1, x)
        start = len(o)
        o += b"xref\n0 %d\n0000000000 65535 f \n" % (len(at) + 1)
        o += b"".join(b"%010d 00000 n \n" % a for a in at)
        return o + b"trailer\n<< /Size %d /Root %d 0 R %s >>\nstartxref\n%d\n%%%%EOF\n" % (
            len(at) + 1, root, b(self.trailer), start)


def b(x):
    return x if isinstance(x, bytes) else x.encode("latin-1")


def lit(t):
    return "(" + t.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)") + ")"


def document(pdf, pages, fonts, page_extra="", res_extra="", catalog="", info=False, media="0 0 612 792"):
    """pages: content strings, or lists of stream numbers."""
    tree, res = pdf.add(), pdf.add()
    pdf.set(res, "<< /Font << %s >> %s >>" % (" ".join("/%s %d 0 R" % f for f in fonts.items()), res_extra))
    kids = []
    for p in pages:
        refs = p if isinstance(p, list) else [pdf.stream(p)]
        c = "[%s]" % " ".join("%d 0 R" % r for r in refs)
        kids.append(pdf.add("<< /Type /Page /Parent %d 0 R /MediaBox [%s] /Resources %d 0 R /Contents %s %s >>"
                            % (tree, media, res, c, page_extra)))
    pdf.set(tree, "<< /Type /Pages /Count %d /Kids [%s] >>" % (len(kids), " ".join("%d 0 R" % k for k in kids)))
    pdf.trailer += " /Info %d 0 R" % pdf.add("<< /Title (Untouched title) >>")
    return pdf.bytes(pdf.add("<< /Type /Catalog /Pages %d 0 R %s >>" % (tree, catalog)))


def write(name, data):
    (OUT / name).write_bytes(data)


# ---- Fonts -------------------------------------------------------------------

def load(path, text=None):
    if (path, text) not in CACHE:
        CACHE[path, text] = Path(path).read_bytes() if text is None else data(cut(path, text))
    return TTFont(io.BytesIO(CACHE[path, text]))


def cut(path, text):
    f = TTFont(path)
    o = subset.Options()
    o.notdef_outline = o.glyph_names = True
    o.hinting = False
    o.layout_features = []
    o.name_IDs = ["*"]
    s = subset.Subsetter(o)
    s.populate(text=text)
    s.subset(f)
    return f


def data(f):
    s = io.BytesIO()
    f.save(s)
    return s.getvalue()


def reload(f):
    return TTFont(io.BytesIO(data(f)))


def gid(f, c):
    return f.getGlyphID(f.getBestCmap()[ord(c)])


def width(f, c):
    return f["hmtx"][f.getBestCmap()[ord(c)]][0] * 1000 / f["head"].unitsPerEm


def box_glyph(size=1200, at=100):
    p = TTGlyphPen(None)
    p.moveTo((at, 0)), p.lineTo((at, size)), p.lineTo((at + size // 2, size)), p.lineTo((at + size // 2, 0)), p.closePath()
    return p.glyph()


def outline(f, c, dx=0):
    """A flat copy of a letter's outline."""
    rec = DecomposingRecordingPen(f.getGlyphSet())
    f.getGlyphSet()[f.getBestCmap()[ord(c)]].draw(rec)
    p = TTGlyphPen(None)
    for op, a in rec.value:
        getattr(p, op)(*[q and (int(q[0]) + dx, int(q[1])) for q in a])
    return p.glyph()


def replace(f, letters, make):
    for c in letters:
        f["glyf"][f.getBestCmap()[ord(c)]] = make(c)
    return reload(f)


def rename(f, family, ps):
    for r in f["name"].names:
        if r.nameID in (1, 16):
            r.string = family
        elif r.nameID in (2, 17):
            r.string = "Regular"
        elif r.nameID == 4:
            r.string = family
        elif r.nameID == 6:
            r.string = ps
    return f


def no_evidence(f):
    """Drops everything that says which letter a glyph is."""
    f = reload(f)
    del f["cmap"]
    f["post"].formatType = 3.0
    return f


def descriptor(pdf, name, prog, key="/FontFile2", flags=32, extra=""):
    ff = pdf.stream(prog, "/Length1 %d %s" % (len(prog), extra))
    return pdf.add("<< /Type /FontDescriptor /FontName /%s /Flags %d /FontBBox [-200 -250 1200 1000] /ItalicAngle 0 "
                   "/Ascent 900 /Descent -200 /CapHeight 700 /StemV 80 %s %d 0 R >>" % (name, flags, key, ff))


def to_unicode(pdf, pairs, digits):
    s = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /X def /CMapType 2 def\n"
    s += "1 begincodespacerange <%s> <%s> endcodespacerange\n" % ("0" * digits, "F" * digits)
    pairs = sorted(pairs)
    for i in range(0, len(pairs), 100):
        part = pairs[i:i + 100]
        s += "%d beginbfchar\n" % len(part)
        s += "".join("<%0*X> <%s>\n" % (digits, c, t.encode("utf-16-be").hex()) for c, t in part) + "endbfchar\n"
    return pdf.stream(s + "endcmap end end\n")


def simple(pdf, f, name="ABCDEF+Lato-Regular", widths=None, tu=None, flags=32, encoding="/Encoding /WinAnsiEncoding",
           codes=None):
    codes = codes or {c: bytes([c]).decode("cp1252", "replace") for c in range(32, 256)}
    cm = f.getBestCmap() or {}
    w = {c: width(f, t) if ord(t) in cm else 0 for c, t in codes.items()}
    w.update(widths or {})
    lo, hi = min(w), max(w)
    d = descriptor(pdf, name, data(f), flags=flags)
    u = " /ToUnicode %d 0 R" % to_unicode(pdf, tu, 2) if tu else ""
    return pdf.add("<< /Type /Font /Subtype /TrueType /BaseFont /%s /FirstChar %d /LastChar %d /Widths [%s] %s "
                   "/FontDescriptor %d 0 R%s >>"
                   % (name, lo, hi, " ".join("%g" % w.get(c, 0) for c in range(lo, hi + 1)), encoding, d, u))


class Cid:
    """Type 0 font over a TrueType program. Codes are CIDs."""

    def __init__(self, pdf, f, letters, name="ABCDEF+Lato-Regular", program=None, says=None, cids=None, tounicode=True,
                 cmap="/Identity-H", mapping=None):
        self.code = {c: (cids[c] if cids else gid(f, c)) for c in letters}
        says = says or {}
        m = " /CIDToGIDMap /Identity" if mapping is None else " /CIDToGIDMap %d 0 R" % pdf.stream(mapping)
        w = " ".join("%d [%g]" % (self.code[c], width(f, c)) for c in letters)
        d = descriptor(pdf, name, data(program or f), flags=4)
        kid = pdf.add("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /%s /CIDSystemInfo << /Registry (Adobe) "
                      "/Ordering (Identity) /Supplement 0 >> /FontDescriptor %d 0 R /W [%s]%s >>" % (name, d, w, m))
        u = " /ToUnicode %d 0 R" % to_unicode(pdf, [(self.code[c], says.get(c, c)) for c in letters], 4) if tounicode else ""
        self.ref = pdf.add("<< /Type /Font /Subtype /Type0 /BaseFont /%s /Encoding %s /DescendantFonts [%d 0 R]%s >>"
                           % (name, cmap, kid, u))

    def hex(self, t):
        return "<" + "".join("%04X" % self.code[c] for c in t) + ">"


def at(x, y, show, font="F1", size=24):
    return "BT /%s %g Tf %g %g Td %s Tj ET\n" % (font, size, x, y, show)


# ---- Traps: subsets with damaged or lying letters ----------------------------

def tt_trap(name, old, new, damage, keep=ASCII + "\u00e9", path=LATO % "Regular", **kw):
    """Simple TrueType font: old text with the damaged program, new text with the sound one."""
    sound = load(path, keep)
    bad = damage(load(path, keep))
    for f, t, n in ((bad, old, name + ".pdf"), (sound, new, name + ".want.pdf")):
        pdf = Pdf()
        write(n, document(pdf, [at(72, 600, lit(t))], {"F1": simple(pdf, f, **kw)}))


def cid_trap(name, old, new, damage=lambda f: f, mapped=None, keep=ASCII + "\u00e9", path=LATO % "Regular", strip=False,
             says=None, tounicode=True, base="ABCDEF+Lato-Regular"):
    sound = load(path, keep)
    bad = damage(load(path, keep))
    for f, t, n in ((bad, old, name + ".pdf"), (sound, new, name + ".want.pdf")):
        pdf = Pdf()
        first = n.endswith("want.pdf")
        letters = keep if first or mapped is None else mapped
        c = Cid(pdf, f, letters, program=no_evidence(f) if strip and not first else f, says=None if first else says,
                tounicode=tounicode or first, name=base)
        write(n, document(pdf, [at(72, 600, c.hex(t))], {"F1": c.ref}))


def drop_cmap(f, letters):
    for t in f["cmap"].tables:
        for c in letters:
            t.cmap.pop(ord(c), None)
    return reload(f)


def traps():
    old, new = "Hand side", "Hand bride"
    gone = [c for c in ASCII + "\u00e9" if c not in "Hand side"]
    letters = [c for c in gone if c != " "]
    empty = lambda f: replace(f, letters, lambda c: Glyph())
    boxed = lambda f: replace(f, letters, lambda c: box_glyph())
    tt_trap("empty_simple", old, new, empty)
    cid_trap("empty_cid", old, new, empty)
    cid_trap("empty_nocode", old, new, empty, mapped="Hand sie")
    tt_trap("box_simple", old, new, boxed)
    cid_trap("box_cid", old, new, boxed)
    cid_trap("box_nocode", old, new, boxed, mapped="Hand sie")
    cid_trap("box_probe", old, new, lambda f: drop_cmap(boxed(f), "QXZWGqxkvw@&89"), mapped="Hand sie")

    def shared(f):
        f = boxed(f)
        for t in f["cmap"].tables:
            for c in letters:
                if ord(c) in t.cmap:
                    t.cmap[ord(c)] = f.getBestCmap()[ord("Q")]
        return reload(f)
    cid_trap("box_shared", old, new, shared, mapped="Hand sie")

    def notdef(dx):
        def go(f):
            rec = DecomposingRecordingPen(f.getGlyphSet())
            f.getGlyphSet()[".notdef"].draw(rec)

            def make(_):
                p = TTGlyphPen(None)
                for op, a in rec.value:
                    getattr(p, op)(*[q and (int(q[0]) + dx, int(q[1])) for q in a])
                return p.glyph()
            return replace(f, letters, make)
        return go
    tt_trap("notdef_copy", old, new, lambda f: replace(f, letters, lambda c: f["glyf"][".notdef"]))
    tt_trap("notdef_redrawn", old, new, notdef(0))  # same shape, points in another order
    tt_trap("notdef_shifted", old, new, notdef(7))

    blank = lambda name: lambda f: (f["glyf"].__setitem__(name, Glyph()), reload(f))[1]
    part = lambda k: lambda f: blank(f["glyf"][f.getBestCmap()[0xE9]].components[k].glyphName)(f)
    keep = "Caf\u00e9 "
    for n, d in (("accent_base", part(0)), ("accent_mark", part(1))):
        tt_trap(n + "_simple", "Caf", "Caf\u00e9", d, keep=keep)
        cid_trap(n + "_cid", "Caf", "Caf\u00e9", d, keep=keep)
    # U+01ED = macron + (o + ogonek): the stripped letter sits two levels down.
    cid_trap("accent_nested", "Caf", "Caf\u01ed", blank("o"), keep="Caf\u01edo ", path=DEJAVU % "DejaVuSans",
             base="ABCDEF+DejaVuSans")

    swap = lambda x, y: {x: y, y: x}
    cid_trap("swap_evidence", "Code 7E", "Code 7A", says=swap("A", "B"))
    for tag, x, y in (("AB", "A", "B"), ("O0", "O", "0"), ("lI", "l", "I"), ("cC", "c", "C"), ("dot", ".", ","),
                      ("sign", "+", "-"), ("bd", "b", "d")):
        old = {"cC": "Hand 7E", "bd": "Size 7E"}.get(tag, "Code 7E")
        cid_trap("swap_blind_" + tag, old, old[:-1] + x, says=swap(x, y), strip=True)
    cid_trap("no_tounicode", "Code 7E", "Code 7A", tounicode=False)
    cid_trap("no_letters", "Code 7E", "Code 7A", tounicode=False, strip=True)
    # The missing letter is missing for good; only another font can draw it.
    tt_trap("blank_used", "Hand side", "Hand sides", lambda f: replace(f, "Handsie", lambda c: Glyph()))

    for n, w in (("widths_wrong", 250), ("widths_zero", 0)):
        tt_trap(n, OLD, NEW, lambda f: f, widths={ord(c): w for c in "sum3457"})
        # The reference has to carry the true widths.
        pdf = Pdf()
        write(n + ".want.pdf", document(pdf, [at(72, 600, lit(NEW))], {"F1": simple(pdf, load(LATO % "Regular", ASCII))}))

    small_caps()
    odd_mapping()
    symbol_names()


def small_caps():
    """One font, two shapes that both read as 'a'; the document uses the small capital elsewhere."""
    f = load(LATO % "Regular", ASCII)
    small = outline(f, "A")
    small.coordinates.scale((0.72, 0.72))
    small.coordinates.toInt()
    f["glyf"][f.getBestCmap()[ord("#")]] = small
    f["hmtx"][f.getBestCmap()[ord("#")]] = (int(width(f, "A") * 2 * 0.72), small.coordinates and min(x for x, _ in small.coordinates))
    f = reload(f)
    for t, n in (("Bet", "small_caps.pdf"), ("Bat", "small_caps.want.pdf")):
        pdf = Pdf()
        c = Cid(pdf, f, ASCII, program=no_evidence(f), says={"#": "a"})
        write(n, document(pdf, [at(72, 640, c.hex("M#D#M#")) + at(72, 600, c.hex(t))], {"F1": c.ref}))


def odd_mapping():
    f = load(LATO % "Regular", ASCII)
    order = list(range(1, len(ASCII) + 1))
    random.Random(5).shuffle(order)
    cids = dict(zip(ASCII, order))
    m = bytearray(2 * (max(order) + 1))
    for c in ASCII:
        m[2 * cids[c]:2 * cids[c] + 2] = gid(f, c).to_bytes(2, "big")
    for t, n in ((OLD, "cidtogid.pdf"), (NEW, "cidtogid.want.pdf")):
        pdf = Pdf()
        c = Cid(pdf, f, ASCII, cids=cids, mapping=bytes(m))
        write(n, document(pdf, [at(72, 600, c.hex(t))], {"F1": c.ref}))
    # The map ends in the middle of the entry for the letter that will be typed.
    last = max(cids[c] for c in OLD)
    typed = next(c for c in ASCII if cids[c] > last and c.isalpha())
    pdf = Pdf()
    c = Cid(pdf, f, ASCII, cids=cids, mapping=bytes(m[:2 * cids[typed] + 1]), program=no_evidence(f))
    write("cidtogid_short.pdf", document(pdf, [at(72, 600, c.hex(OLD))], {"F1": c.ref}))
    write("cidtogid_short.txt", typed.encode())


def symbol_names():
    """Symbolic TrueType with a (3,0) cmap; /Differences names contradict it."""
    f = load(LATO % "Regular", ASCII)
    table = CmapSubtable.newSubtable(4)
    table.platformID, table.platEncID, table.language = 3, 0, 0
    table.cmap = {0xF000 + ord(c): f.getBestCmap()[ord(c)] for c in ASCII}
    g = load(LATO % "Regular", ASCII)
    g["cmap"].tables = [table]
    w = {ord(c): width(f, c) for c in ASCII}
    for t, n, enc in (("Code 7E", "differences_lie.pdf", "/Encoding << /Differences [65 /B /A] >>"),
                      ("Code 7A", "differences_lie.want.pdf", "")):
        pdf = Pdf()
        says = [(ord(c), c) for c in ASCII]
        write(n, document(pdf, [at(72, 600, lit(t))],
                          {"F1": simple(pdf, g if enc else f, widths=w, tu=says, flags=4 if enc else 32,
                                        encoding=enc or "/Encoding /WinAnsiEncoding")}))


# ---- Traps: CFF and Type 1 -----------------------------------------------------

def cff_doc(name, text, build):
    pdf = Pdf()
    ref, enc = build(pdf)
    write(name, document(pdf, [at(72, 600, enc(text))], {"F1": ref}))


def cff_fonts():
    f = load(NIMBUS, ASCII)
    cm = f.getBestCmap()

    def custom(pdf):
        """Bare CFF whose own encoding is the only map from codes to letters."""
        g = load(NIMBUS, ASCII)
        top = g["CFF "].cff.topDictIndex[0]
        codes = {c: 40 + 2 * i if i < 90 else 41 + 2 * (i - 90) for i, c in enumerate(ASCII)}
        e = [".notdef"] * 256
        for c, n in codes.items():
            e[n] = cm[ord(c)]
        top.Encoding = e
        prog = g["CFF "].compile(g)
        w = {n: width(f, c) for c, n in codes.items()}
        d = descriptor(pdf, "ABCDEF+NimbusSans-Regular", prog, "/FontFile3", 4, "/Subtype /Type1C")
        u = to_unicode(pdf, [(n, c) for c, n in codes.items()], 2)
        ref = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+NimbusSans-Regular /FirstChar 0 /LastChar 255 "
                      "/Widths [%s] /FontDescriptor %d 0 R /ToUnicode %d 0 R >>"
                      % (" ".join("%g" % w.get(i, 0) for i in range(256)), d, u))
        return ref, lambda t: "<" + "".join("%02X" % codes[c] for c in t) + ">"

    def keyed(pdf):
        """CID-keyed CFF whose CIDs differ from its glyph numbers."""
        g = load(NIMBUS, ASCII)
        cff = g["CFF "].cff
        top = cff.topDictIndex[0]
        order = g.getGlyphOrder()
        names = {n: "cid%05d" % (1000 + 3 * i) if i else ".notdef" for i, n in enumerate(order)}
        cs = top.CharStrings
        cs.charStrings = {names[n]: i for n, i in cs.charStrings.items()}
        top.charset = [names[n] for n in order]
        fd = FontDict()
        fd.Private = top.Private
        fd.FontName = "NimbusSans-Regular"
        arr = FDArrayIndex()
        arr.append(fd)
        top.FDArray = arr
        top.FDSelect = FDSelect()
        top.FDSelect.format = 3
        top.FDSelect.gidArray = [0] * len(order)
        cs.fdArray, cs.fdSelect = arr, top.FDSelect
        for i in range(len(order)):
            cs.charStringsIndex[i].fdSelectIndex = 0
        for k in ("Private", "Encoding"):
            top.rawDict.pop(k, None)
            if hasattr(top, k):
                delattr(top, k)
        top.order = ["ROS"] + [k for k in top.order if k not in ("ROS", "Private", "Encoding")] + ["FDArray", "FDSelect"]
        top.ROS = ("Adobe", "Identity", 0)
        g.setGlyphOrder([names[n] for n in order])
        out = io.BytesIO()
        cff.compile(out, g)
        cid = {c: 1000 + 3 * order.index(cm[ord(c)]) for c in ASCII}
        d = descriptor(pdf, "ABCDEF+NimbusSans-Regular", out.getvalue(), "/FontFile3", 4, "/Subtype /CIDFontType0C")
        kid = pdf.add("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /ABCDEF+NimbusSans-Regular /CIDSystemInfo << "
                      "/Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor %d 0 R /W [%s] >>"
                      % (d, " ".join("%d [%g]" % (cid[c], width(f, c)) for c in ASCII)))
        u = to_unicode(pdf, [(n, c) for c, n in cid.items()], 4)
        ref = pdf.add("<< /Type /Font /Subtype /Type0 /BaseFont /ABCDEF+NimbusSans-Regular /Encoding /Identity-H "
                      "/DescendantFonts [%d 0 R] /ToUnicode %d 0 R >>" % (kid, u))
        return ref, lambda t: "<" + "".join("%04X" % cid[c] for c in t) + ">"

    for n, build in (("cff_custom", custom), ("cff_cid", keyed)):
        cff_doc(n + ".pdf", OLD, build)
        cff_doc(n + ".want.pdf", NEW, build)


def segments(font):
    """Clear, encrypted and trailing part of a Type 1 font, without PFB headers."""
    raw = font if isinstance(font, bytes) else Path(font).read_bytes()
    parts, i = [], 0
    while raw[i] == 128 and raw[i + 1] != 3:
        n = int.from_bytes(raw[i + 2:i + 6], "little")
        parts.append((raw[i + 1], raw[i + 6:i + 6 + n]))
        i += 6 + n
    clear = parts[0][1]
    secret = b"".join(d for k, d in parts if k == 2)
    return clear, secret, b"".join(d for k, d in parts[1:] if k == 1)


def type1(pdf, segs, widths):
    clear, secret, tail = segs
    d = descriptor(pdf, "NimbusSans-Regular", clear + secret + tail, "/FontFile", 32)
    ff = pdf.stream(clear + secret + tail, "/Length1 %d /Length2 %d /Length3 %d" % (len(clear), len(secret), len(tail)))
    pdf.set(d, pdf.objs[d - 1].replace(pdf.objs[d - 1].split(b"/FontFile ")[1], b"%d 0 R >>" % ff))
    return pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /NimbusSans-Regular /Encoding /WinAnsiEncoding /FirstChar 32 "
                   "/LastChar 255 /Widths [%s] /FontDescriptor %d 0 R >>" % (" ".join("%g" % w for w in widths), d))


def type1_fonts():
    f = TTFont(NIMBUS)
    cm = f.getBestCmap()
    w = [width(f, t) if ord(t) in cm else 0 for t in (bytes([c]).decode("cp1252", "replace") for c in range(32, 256))]
    full = segments(NIMBUS_T1)
    for t, n in ((OLD, "type1.pdf"), (NEW, "type1.want.pdf"), ("Caf\u00e9", "type1_seac.want.pdf")):
        pdf = Pdf()
        write(n, document(pdf, [at(72, 600, lit(t))], {"F1": type1(pdf, full, w)}))

    # 'eacute' borrows 'e' through seac, and 'e' was emptied by the subsetter.
    t1 = t1Lib.T1Font(NIMBUS_T1)
    t1.parse()
    cs = t1.font["CharStrings"]
    for name, prog in (("e", [0, 556, "hsbw", "endchar"]),
                       ("eacute", [0, 556, "hsbw", 0, 111, 0, 101, 194, "seac"])):
        c = T1CharString(program=prog, subrs=[])
        c.compile()
        cs[name] = c
    parts = t1.createData() if not hasattr(t1, "getData") else t1.getData()
    head, _, rest = parts.partition(b"eexec")
    clear = head + b"eexec\n"
    rest = rest.lstrip(b"\r\n")
    cut = rest.rfind(b"0" * 64)
    while cut > 0 and rest[cut - 1:cut] in (b"0", b"\n", b"\r"):
        cut -= 1
    pdf = Pdf()
    write("type1_seac.pdf", document(pdf, [at(72, 600, lit("Caf"))], {"F1": type1(pdf, (clear, rest[:cut], rest[cut:]), w)}))


# ---- Structure -------------------------------------------------------------------

FULL = None


def body(pdf):
    return simple(pdf, FULL, name="Lato-Regular")


FIRST, LAST = at(72, 660, lit("First line stays")), at(72, 540, lit("Last line stays"))


def pages(name, make, want=True, **kw):
    """make(text) returns the content of the page(s); the engine has to get from OLD to NEW."""
    for t, n in ((OLD, name + ".pdf"), (NEW, name + ".want.pdf")):
        if t == NEW and not want:
            continue
        pdf = Pdf()
        c = make(t)
        write(n, document(pdf, c if isinstance(c, list) else [c], {"F1": body(pdf)}, **kw))


def letters_at(t):
    x, o = 0, "BT /F1 24 Tf 72 600 Td\n"
    for c in t:
        o += "%s Tj %.4f 0 Td\n" % (lit(c), width(FULL, c) * 0.024)
    return o + "ET\n"


def split_show(t):
    return "BT /F1 24 Tf 72 600 Td (%s) Tj (%s) Tj [(%s)] TJ ET\n" % (t[:4], t[4:9], t[9:])


def structure():
    pages("plain", lambda t: FIRST + at(72, 600, lit(t)) + LAST)
    pages("split_ops", lambda t: FIRST + split_show(t) + LAST)
    pages("letter_td", lambda t: FIRST + letters_at(t) + LAST)
    pages("kerned", lambda t: FIRST + "BT /F1 24 Tf 72 600 Td [(In) 30 (v) 40 (oi) -20 (ce to) 25 (tal 1) 60 (20)] TJ ET\n" + LAST,
          want=False)
    pages("quote", lambda t: "BT /F1 24 Tf 60 TL 72 720 Td (First line stays) ' %s ' (Last line stays) ' ET" % lit(t))
    pages("dquote", lambda t: 'BT /F1 24 Tf 60 TL 72 720 Td (First line stays) \' 3 0.5 %s " (Last line stays) \' ET' % lit(t))
    pages("state", lambda t: "BT /F1 24 Tf 0.5 Tc 2 Tw 90 Tz 3 Ts 40 TL 72 640 Td (First line stays) Tj T* %s Tj T* "
          "(Last line stays) Tj 0 Tc 0 Tw 100 Tz 0 Ts T* (Plain again) Tj ET" % lit(t))
    # A second show operator continues where the edited one ends.
    pages("continues", lambda t: "BT /F1 24 Tf 72 600 Td %s Tj 0 -30 Td (Below one) Tj ( and more) Tj ET" % lit(t))
    pages("q_unbalanced", lambda t: "Q Q q 1 0 0 rg q " + at(72, 600, lit(t)) + "Q Q Q " + LAST)
    pages("color", lambda t: FIRST + "0.8 0.1 0.2 rg " + at(72, 600, lit(t)) + "0 g " + LAST)
    pages("rotated", lambda t: FIRST + "BT /F1 24 Tf 0.866025 0.5 -0.5 0.866025 150 200 Tm %s Tj ET\n" % lit(t))
    pages("mirrored", lambda t: FIRST + "BT /F1 24 Tf -1 0 0 1 500 600 Tm %s Tj ET\n" % lit(t))
    pages("negative_size", lambda t: FIRST + "BT /F1 -24 Tf -1 0 0 -1 72 600 Tm %s Tj ET\n" % lit(t))
    for r in (90, 180, 270):
        pages("rotate%d" % r, lambda t: FIRST + at(72, 600, lit(t)) + LAST,
              page_extra="/Rotate %d /CropBox [40 100 500 742]" % r)
    pages("invisible", lambda t: FIRST + "BT 3 Tr /F1 24 Tf 72 600 Td %s Tj ET" % lit(t), want=False)
    pages("clip_text", lambda t: FIRST + "q BT 7 Tr /F1 24 Tf 72 600 Td %s Tj ET 1 0 0 rg 0 580 600 60 re f Q" % lit(t), want=False)
    pages("stroke", lambda t: FIRST + "BT 1 Tr 1 w /F1 24 Tf 72 600 Td %s Tj ET 0 Tr " % lit(t))
    pages("fill_stroke", lambda t: FIRST + "BT 2 Tr 1 0 0 RG 1 w /F1 24 Tf 72 600 Td %s Tj ET 0 Tr " % lit(t))
    pages("fake_bold", lambda t: FIRST + at(72, 600, lit(t)) + at(72.4, 600, lit(t)), want=False)
    pages("shadow", lambda t: FIRST + "0.6 g " + at(74.2, 597.8, lit(t)) + "0 g " + at(72, 600, lit(t)))
    pages("covered", lambda t: at(72, 600, lit(t)) + "1 g 60 590 400 40 re f 0 g", want=False)
    pages("covered_right", lambda t: at(72, 600, lit("Invoice")) + "1 g 160 590 400 40 re f 0 g", want=False)
    pages("white", lambda t: "1 g " + at(72, 600, lit(t)), want=False)
    pages("clipped", lambda t: "q 60 580 110 60 re W n " + at(72, 600, lit("Invoice")) + "Q ", want=False)
    pages("neighbour", lambda t: at(72, 600, lit(t)) + at(300, 600, lit("9,99")), want=False)
    pages("narrow_page", lambda t: at(420, 600, lit("Invoice")), want=False)
    pages("zero_size", lambda t: FIRST + at(72, 600, lit(t), size=0), want=False)
    pages("huge_numbers", lambda t: "1e40 Tr 99999999999999999999999999 0 0 1 0 0 cm 1 0 0 1 --5 3.4.5 Tm " +
          "BT 4e39 Tr /F1 99999999999999999999999999999999999999999 Tf 1 2 Td (big) Tj ET\n" + FIRST, want=False)
    pages("huge_after", lambda t: "q 99999999999999999999 0 0 99999999999999999999 0 0 cm " + FIRST + "Q " + at(72, 600, lit(t)))
    pages("huge_font", lambda t: at(72, 600, lit(t), size=2e6), want=False)
    dice = random.Random(4)
    spots = [(dice.choice([7, 8, 9, 10, 10.5, 11, 12, 14, 18]), round(dice.uniform(50, 150), 3)) for _ in range(60)]
    pages("positions", lambda t: "".join(at(x, 770 - 12.3 * i, lit(t), size=s) for i, (s, x) in enumerate(spots)), want=False)
    pages("empty_page", lambda t: "", want=False)
    streams()
    forms()
    alt_text()
    odd_fonts()
    layers()
    trees()
    files()
    sabotage()


def streams():
    for t, n in ((OLD, "shared_contents"), (NEW, "shared_contents.want")):
        pdf = Pdf()
        f = body(pdf)
        first, last = pdf.stream(FIRST), pdf.stream(LAST)
        mine, orig = pdf.stream(at(72, 600, lit(t))), pdf.stream(at(72, 600, lit(OLD)))
        write(n + ".pdf", document(pdf, [[first, mine if t == NEW else orig, last], [first, orig, last]], {"F1": f}))
        pdf = Pdf()
        f = body(pdf)
        parts = [pdf.stream(x) for x in ("BT /F1 24 Tf 72 600", "Td [%s" % lit(t), "] TJ ET", LAST)]
        write(n.replace("shared_contents", "split_streams") + ".pdf", document(pdf, [parts], {"F1": f}))

    # Raw image bytes that contain an end marker and text operators.
    fake = b"\x10\xff EI Q 1 0 0 1 9 9 cm BT /F1 24 Tf (Fake) Tj ET     \x01\xfe"
    fake += bytes(random.Random(1).randrange(256) for _ in range(32 * 32 - len(fake)))
    img = lambda d: "q 60 0 0 60 400 300 cm BI /W 32 /H 32 /CS /G /BPC 8 ID " + d.decode("latin-1") + "\nEI Q\n"
    plain = bytes(random.Random(2).randrange(256) for _ in range(500)) + b"\nEI\x80\x90 EI\x01" + b"\x81" * 600
    pages("inline_image", lambda t: FIRST + img(plain[:1024]) + at(72, 600, lit(t)) + LAST)
    pages("inline_fake", lambda t: FIRST + img(fake) + at(72, 600, lit(t)) + LAST)


def forms():
    def go(name, make):
        for t, n in ((OLD, name + ".pdf"), (NEW, name + ".want.pdf")):
            pdf = Pdf()
            f = body(pdf)
            res = "/Resources << /Font << /F1 %d 0 R >> >>" % f
            form = lambda c, extra="": pdf.stream(c, "/Type /XObject /Subtype /Form /BBox [0 0 612 792] %s %s" % (res, extra))
            content, xo, more = make(form, t)
            write(n, document(pdf, content, {"F1": f}, res_extra="/XObject << %s >> %s" % (
                " ".join("/%s %d 0 R" % x for x in xo.items()), more)))

    line = lambda t: at(72, 600, lit(t))
    go("form", lambda form, t: ([FIRST + "/A Do " + LAST], {"A": form(line(t), "/Matrix [1 0 0 1 5 -5]")}, ""))

    for t, n in ((OLD, "form_nested.pdf"), (NEW, "form_nested.want.pdf")):
        pdf = Pdf()
        f = body(pdf)
        head = "/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> " % f
        inner = pdf.stream(line(t), head + ">>")
        outer = pdf.stream("q 0.9 0 0 0.9 10 60 cm /B Do Q " + LAST, head + "/XObject << /B %d 0 R >> >>" % inner)
        write(n, document(pdf, [FIRST + "/A Do"], {"F1": f}, res_extra="/XObject << /A %d 0 R >>" % outer))
    go("form_twice", lambda form, t: (["/A Do q 1 0 0 1 0 -200 cm /B Do Q"],
                                      {"A": form(line(t)), "B": form(line(OLD))} if t == NEW else
                                      dict.fromkeys("AB", form(line(t))), ""))
    go("form_two_pages", lambda form, t: ([FIRST + "/A Do", LAST + "/B Do"],
                                          {"A": form(line(t)), "B": form(line(OLD))} if t == NEW else
                                          dict.fromkeys("AB", form(line(t))), ""))

    pdf = Pdf()
    f = body(pdf)
    a = pdf.add()
    d = b(line(OLD) + "/A Do")
    pdf.set(a, b"<< /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> /XObject << /A %d 0 R "
            b">> >> /Length %d >>\nstream\n%s\nendstream" % (f, a, len(d), d))
    write("form_cyclic.pdf", document(pdf, [FIRST + "/A Do"], {"F1": f}, res_extra="/XObject << /A %d 0 R >>" % a))

    for t, n in ((OLD, "gs_font.pdf"), (NEW, "gs_font.want.pdf")):
        pdf = Pdf()
        f = body(pdf)
        write(n, document(pdf, [FIRST + "BT /G gs 72 600 Td %s Tj ET" % lit(t)], {"F1": f},
                          res_extra="/ExtGState << /G << /Font [%d 0 R 24] >> >>" % f))


def alt_text():
    X = lambda t: sum(width(FULL, c) for c in t) * 0.012
    PAY = "Please pay the whole amount of this long invoice in "
    span = lambda alt, c: "/Span << /ActualText (%s) >> BDC %s EMC\n" % (alt, c)
    pages("alt_inline", lambda t: FIRST + span(t, at(72, 600, lit(t))) + LAST)
    # The usual reason for replacement text: a word broken over two lines.
    pages("alt_hyphen", lambda t: at(72, 600, lit("The quick brown fox jumps over the lazy dog and shows an "), size=12) +
          "/Span << /ActualText (example) >> BDC " + at(72 + X("The quick brown fox jumps over the lazy dog and shows an "), 600, lit("exam-"), size=12) +
          at(72, 580, lit("ple"), size=12) + "EMC\n" +
          at(72 + X("ple"), 580, lit(" of more words than anyone needs for a simple test like this"), size=12) + LAST, want=False)
    pages("alt_other", lambda t: at(72, 600, lit(PAY), size=12) + span("sterling", at(72 + X(PAY), 600, lit("GBP"), size=12)) + LAST, want=False)
    pages("alt_property", lambda t: FIRST + "/Span /P1 BDC " + at(72, 600, lit(t)) + "EMC " + LAST, want=False,
          res_extra="/Properties << /P1 << /ActualText (%s) >> >>" % OLD)

    for name, tree in (("alt_struct", True), ("alt_struct_orphan", False)):
        pdf = Pdf()
        f = body(pdf)
        page_no = len(pdf.objs) + 5  # font objects, tree, resources, content, then the page
        elem, root = pdf.add(), pdf.add()
        page_no = len(pdf.objs) + 4
        pdf.set(elem, "<< /Type /StructElem /S /Span /P %d 0 R /Pg %d 0 R /K 0 /ActualText (%s) >>" % (root, page_no, OLD))
        pdf.set(root, "<< /Type /StructTreeRoot /K [%d 0 R] %s >>"
                % (elem, "/ParentTree << /Nums [0 [%d 0 R]] >>" % elem if tree else ""))
        write(name + ".pdf", document(pdf, ["/Span << /MCID 0 >> BDC " + at(72, 600, lit(OLD)) + "EMC " + LAST], {"F1": f},
                                      page_extra="/StructParents 0", catalog="/StructTreeRoot %d 0 R /MarkInfo << /Marked true >>" % root))


def odd_fonts():
    pdf = Pdf()
    p = [pdf.stream("600 0 0 0 500 700 d1 0 0 500 700 re f"), pdf.stream("600 0 0 0 500 700 d1 0 0 m 500 0 l 250 700 l f")]
    t3 = pdf.add("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 600 700] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /A %d 0 R "
                 "/B %d 0 R >> /Encoding << /Differences [65 /A /B] >> /FirstChar 65 /LastChar 66 /Widths [600 600] >>" % tuple(p))
    write("type3.pdf", document(pdf, [at(72, 600, lit("ABBA"))], {"F1": t3}))

    f = load(LATO % "Regular", ASCII)
    pdf = Pdf()
    c = Cid(pdf, f, ASCII, cmap="/Identity-V")
    write("vertical.pdf", document(pdf, [at(300, 700, c.hex("ABBA"))], {"F1": c.ref}))
    hebrew = "\u05e9\u05dc\u05d5\u05dd"
    f = load(DEJAVU % "DejaVuSans", ASCII + hebrew)
    pdf = Pdf()
    c = Cid(pdf, f, ASCII + hebrew, name="ABCDEF+DejaVuSans")
    write("hebrew.pdf", document(pdf, [at(72, 600, c.hex(hebrew[::-1])) + at(72, 500, c.hex("Latin"))], {"F1": c.ref}))
    # No Devanagari font needed: only what the codes stand for matters.
    f = load(LATO % "Regular", ASCII)
    pdf = Pdf()
    c = Cid(pdf, f, ASCII, program=no_evidence(f), says={"A": "\u0939", "B": "\u093f", "C": "\u0928"})
    write("indic.pdf", document(pdf, [at(72, 600, c.hex("ABC"))], {"F1": c.ref}))
    pdf = Pdf()
    h = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    write("not_embedded.pdf", document(pdf, [at(72, 600, lit(OLD))], {"F1": h}))


def layers():
    for name, prop in (("layer_off", "%d 0 R"), ("layer_all_on", "<< /Type /OCMD /P /AllOn /OCGs [%d 0 R %d 0 R] >>")):
        pdf = Pdf()
        f = body(pdf)
        off, on = (pdf.add("<< /Type /OCG /Name (%s) >>" % n) for n in ("Off", "On"))
        p = prop % ((off,) if prop.count("%d") == 1 else (off, on))
        write(name + ".pdf", document(pdf, [FIRST + "/OC /L BDC " + at(72, 600, lit(OLD)) + "EMC"], {"F1": f},
                                      res_extra="/Properties << /L %s >>" % p,
                                      catalog="/OCProperties << /OCGs [%d 0 R %d 0 R] /D << /OFF [%d 0 R] /ON [%d 0 R] >> >>"
                                      % (off, on, off, on)))


def trees():
    for t, n in ((OLD, "inherited.pdf"), (NEW, "inherited.want.pdf")):
        pdf = Pdf()
        f = body(pdf)
        c, other = pdf.stream(at(72, 600, lit(t))), pdf.stream(FIRST)
        top, mid, p1, p2 = (pdf.add() for _ in range(4))
        pdf.set(top, "<< /Type /Pages /Count 2 /Kids [%d 0 R] /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> >>" % (mid, f))
        pdf.set(mid, "<< /Type /Pages /Parent %d 0 R /Count 2 /Kids [%d 0 R %d 0 R] >>" % (top, p1, p2))
        pdf.set(p1, "<< /Type /Page /Parent %d 0 R /Contents %d 0 R >>" % (mid, c))
        pdf.set(p2, "<< /Type /Page /Parent %d 0 R /Contents %d 0 R >>" % (mid, other))
        write(n, pdf.bytes(pdf.add("<< /Type /Catalog /Pages %d 0 R >>" % top)))

    def tree(name, top, page="/Type /Page /MediaBox [0 0 612 792]"):
        pdf = Pdf()
        f = body(pdf)
        c, r, p = pdf.stream(at(72, 600, lit(OLD))), pdf.add(), pdf.add()
        pdf.set(p, "<< /Parent %d 0 R %s /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (r, page, f, c))
        pdf.set(r, top.replace("P", "%d 0 R" % p).replace("R!", "%d 0 R" % r).replace("@", "/Type /Pages"))
        write(name + ".pdf", pdf.bytes(pdf.add("<< /Type /Catalog /Pages %d 0 R >>" % r)))
    tree("tree_same_page_twice", "<< @ /Count 2 /Kids [P P] >>")
    tree("tree_wrong_count", "<< @ /Count 9 /Kids [P] >>")
    tree("tree_loop", "<< @ /Count 2 /Kids [P R!] >>")
    tree("tree_no_type", "<< /Count 1 /Kids [P] >>", page="/MediaBox [0 0 612 792]")
    tree("tree_no_mediabox", "<< @ /Count 1 /Kids [P] >>", page="/Type /Page")


def sabotage():
    """A page with one of everything the check after saving has to protect."""
    pdf = Pdf()
    f = body(pdf)
    dice = random.Random(3)
    noise = "%" + "".join(dice.choice(ASCII[33:90]) for _ in range(400)) + "\n"
    page = noise + FIRST + "0 0 1 rg " + at(72, 600, lit(OLD)) + "0 g " + LAST
    page += "BT 3 Tr /F1 24 Tf 72 400 Td (Hidden words) Tj ET 0 Tr\n"
    page += "/Span << /ActualText (sterling) >> BDC " + at(72, 300, lit("GBP")) + "EMC\n"
    note = pdf.add("<< /Type /Annot /Subtype /Link /Rect [10 10 50 50] /Border [0 0 0] /Contents (Note text) "
                   "/A << /S /URI /URI (https://example.org/a) >> >>")
    write("sabotage.pdf", document(pdf, [page, at(72, 600, lit("Other page"))], {"F1": f}, page_extra="/Annots [%d 0 R]" % note))


def restyled(both, runs, w):
    """Lines that get another size or colour. The colour is 1A80E6, and 30 takes the place of 24."""
    new, back, r = "0.10197 0.50197 0.90197 rg ", "0 g ", lit
    both("size", at(72, 600, r(OLD)), new + at(72, 600, r(NEW), size=30) + back)
    both("size_only", at(72, 600, r(OLD)), at(72, 600, r(OLD), size=30))
    both("size_small", at(72, 600, r(OLD)), at(72, 600, r(OLD), size=9))
    both("color_only", at(72, 600, r(OLD)), new + at(72, 600, r(OLD)) + back)
    # Two columns in one operator, and a third right after it. None of them may follow.
    wide = w(OLD, 24)
    column = lambda t, size, color, gap: (color + "BT /F1 %d Tf 72 600 Td %s Tj ET " % (size, r(t)) + back +
                                          "BT /F1 24 Tf %.3f 600 Td (Right) Tj %.3f 0 Td (Up) Tj 0 -30 Td (Below) Tj ET\n"
                                          % (72 + wide + gap * 0.024, w("Right", 24) + 117.6))
    both("size_columns", "BT /F1 24 Tf 72 600 Td [%s -6500 (Right) -4900] TJ (Up) Tj %.3f -30 Td (Below) Tj ET\n"
         % (r(OLD), wide + 273.6 + w("Right", 24)), column(OLD, 28, new, 6500))
    # Spacing, width and height of the letters are all in the text state.
    state = lambda t, k, c: c + "BT /F1 %g Tf %g Tc %g Tw 90 Tz %g Ts 72 600 Td %s Tj ET 0 Tc 0 Tw 100 Tz 0 Ts " % (24 * k, 0.5 * k, 2 * k, 3, r(t)) + back
    both("size_state", "BT /F1 24 Tf 0.5 Tc 2 Tw 90 Tz 3 Ts 40 TL 72 600 Td %s Tj T* (Plain again) Tj ET 0 Tc 0 Tw 100 Tz 0 Ts " % r(OLD),
         state(OLD, 1.25, new) + "BT /F1 24 Tf 0.5 Tc 2 Tw 90 Tz 3 Ts 72 560 Td (Plain again) Tj ET 0 Tc 0 Tw 100 Tz 0 Ts ")
    script = lambda k: runs(600, ("Use a", 24 * k, 0), ("1", 15 * k, -5 * k), (" and b", 24 * k, 0), ("2", 15 * k, 9 * k), (" now", 24 * k, 0))
    both("size_scripts", script(1), new + script(1.25) + back)
    rise = lambda k: "BT /F1 %g Tf 72 600 Td (Use a) Tj /F1 %g Tf %g Ts (12) Tj /F1 %g Tf 0 Ts ( now) Tj ET " % (24 * k, 15 * k, 9 * k, 24 * k)
    both("size_rise", rise(1), new + rise(1.25) + back)
    slant = lambda k: "BT /F1 %g Tf 1 0 0.3 1 72 600 Tm (Use a) Tj /F1 %g Tf %g Ts (12) Tj /F1 %g Tf 0 Ts ( now) Tj ET " % (24 * k, 15 * k, 9 * k, 24 * k)
    both("size_slanted", slant(1), new + slant(1.25) + back)
    mixed = lambda k, a, c: a + runs(600, ("Auto ", 24 * k, 0)) + c + "BT /F1 %g Tf %.3f 600 Td (for all) Tj ET " % (17 * k, 72 + w("Auto ", 24 * k)) + back
    both("size_mixed", mixed(1, "1 0 0 rg ", "0 0.5 0 rg "), mixed(1.25, new, new))
    both("size_rotated", "BT /F1 24 Tf 0.866025 0.5 -0.5 0.866025 150 200 Tm %s Tj ET\n" % r(OLD),
         new + "BT /F1 30 Tf 0.866025 0.5 -0.5 0.866025 150 200 Tm %s Tj ET\n" % r(OLD) + back)
    both("size_negative", "BT /F1 -24 Tf -1 0 0 -1 72 600 Tm %s Tj ET\n" % r(OLD), new + "BT /F1 -30 Tf -1 0 0 -1 72 600 Tm %s Tj ET\n" % r(OLD) + back)
    both("size_quote", "BT /F1 24 Tf 30 TL 72 630 Td 1 0.5 %s \" (Plain again) ' ET 0 Tw 0 Tc " % r(OLD),
         new + "BT /F1 30 Tf 1.25 Tw 0.625 Tc 72 600 Td %s Tj ET " % r(OLD) + back + "BT /F1 24 Tf 1 Tw 0.5 Tc 72 570 Td (Plain again) Tj ET 0 Tw 0 Tc ")

    # Every way to set a colour, which then goes on for what follows: a line of text and a square.
    spaces = ("/ColorSpace << /Cal [/CalRGB << /WhitePoint [0.9505 1 1.089] /Gamma [2.2 2.2 2.2] >>] "
              "/Spot [/Separation /Orange /DeviceCMYK << /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0 0.5 1 0] /N 1 >>] "
              "/Idx [/Indexed /DeviceRGB 1 <FF0000008000>] /Tile [/Pattern /DeviceRGB] >> /ExtGState << /Half << /ca 0.5 >> >>")
    follow = "BT /F1 24 Tf 72 570 Td (Goes on) Tj ET 72 500 40 40 re f 0 g "
    for name, color in (("gray", "0.4 g"), ("rgb", "0.123456789 .7 0.2 rg"), ("cmyk", "0.1 0.9 0.3 0.2 k"), ("cal", "/Cal cs 0.2 0.5 0.7 sc"),
                        ("spot", "/Spot cs 0.8 scn"), ("indexed", "/Idx cs 1 sc"), ("initial", "/DeviceCMYK cs"), ("implied", "1 0 0 rg 0 0.6 0 sc"),
                        ("half", "/Half gs 0.8 0.1 0.2 rg")):
        for t, suffix in ((OLD, ".pdf"), (NEW, ".want.pdf")):
            pdf = Pdf()
            page = "q " + color + " " + (at(72, 600, r(OLD)) if t == OLD else "q " + new + at(72, 600, r(OLD)) + "Q ") + follow + "Q "
            write("color_" + name + suffix, document(pdf, [FIRST + page + LAST], {"F1": body(pdf)}, res_extra=spaces))

    # A form takes over the colour of the page. Its own names may stand for other colours.
    def form(name, color, inside, want=True):
        for t, suffix in ((OLD, ".pdf"), (NEW, ".want.pdf")):
            if t == NEW and not want:
                continue
            pdf = Pdf()
            f = body(pdf)
            line = at(72, 600, r(OLD)) if t == OLD else "q " + new + at(72, 600, r(OLD)) + "Q "
            x = pdf.stream(line + follow, "/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> %s >>" % (f, inside))
            write(name + suffix, document(pdf, [color + " /A Do 200 500 40 40 re f"], {"F1": f}, res_extra="/XObject << /A %d 0 R >> %s" % (x, spaces)))
    form("color_form", "0.8 0.1 0.2 rg", "")
    form("color_form_same", "/Spot cs 0.8 scn", spaces)
    form("color_form_lost", "/Spot cs 0.8 scn", "", want=False)
    form("color_form_other", "/Spot cs 0.8 scn", spaces.replace("0 0.5 1 0", "1 0 0 0"), want=False)
    form("color_form_default", "0.8 0.1 0.2 rg", "/ColorSpace << /DefaultRGB [/CalRGB << /WhitePoint [0.9505 1 1.089] /Gamma [1 1 1] >>] >>", want=False)
    for name, color in (("color_pattern", "/Pattern cs /P scn"), ("color_tile", "/Tile cs 1 0 0 /U scn")):
        pdf = Pdf()
        f = body(pdf)
        tile = lambda kind, c: pdf.stream(c + "0 0 4 4 re f", "/Type /Pattern /PatternType 1 /PaintType %d /TilingType 1 /BBox [0 0 4 4] "
                                          "/XStep 4 /YStep 4 /Resources << >>" % kind)
        write(name + ".pdf", document(pdf, [FIRST + color + " " + at(72, 600, r(OLD)) + "0 g " + LAST], {"F1": f},
                                      res_extra="/Pattern << /P %d 0 R /U %d 0 R >> %s" % (tile(1, "0.8 0 0 rg "), tile(2, ""), spaces)))
    pages("size_crowded", lambda t: at(72, 640, lit("Above this line"), size=20) + at(72, 615, lit(t), size=20) + at(72, 590, lit("Below this line"), size=20), want=False)
    pages("size_low_frame", lambda t: "q 60 590 500 32 re W n " + at(72, 600, lit(t)) + "Q ", want=False)
    pages("size_in_box", lambda t: "0.9 g 60 592 500 30 re f 0 g " + at(72, 600, lit(t)), want=False)
    pages("size_near_top", lambda t: at(72, 770, lit(t)), want=False)
    pages("color_on_blue", lambda t: "0.10197 0.50197 0.90197 rg 60 592 500 30 re f 0 g " + at(72, 600, lit(t)), want=False)


def files():
    pdf = Pdf()
    dice = random.Random(3)
    noise = "%" + "".join(dice.choice(ASCII[33:90]) for _ in range(400)) + "\n"
    page = noise + FIRST + "0.8 0.1 0.2 rg BT /F1 24 Tf 0.5 Tc 2 Tw 3 Ts 72 600 Td [(A b) -3000 %s -4000 (Right now)] TJ 0 -30 Td (Below it) Tj ET 72 500 9 9 re f" % lit(OLD)
    write("size_sabotage.pdf", document(pdf, [page], {"F1": body(pdf)}))
    plain = (OUT / "plain.pdf").read_bytes()
    at_ = plain.rfind(b"startxref")
    # A filled field shows its appearance, here a black square. The field itself isn't on the page's own content.
    pdf = Pdf()
    f = body(pdf)
    look = pdf.stream("0 g 0 0 100 100 re f", "/Type /XObject /Subtype /Form /BBox [0 0 100 100]")
    field = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (total) /V (12) /F 4 /Rect [300 300 400 400] /AP << /N %d 0 R >> >>" % look)
    write("form_field.pdf", document(pdf, [at(72, 600, lit(OLD))], {"F1": f}, page_extra="/Annots [%d 0 R]" % field,
                               catalog="/AcroForm << /Fields [%d 0 R] >>" % field))
    pdf = Pdf()
    write("colour.pdf", document(pdf, ["1 0.502 0 rg 200 200 200 200 re f"], {"F1": body(pdf)}))
    # A point wide and endlessly long.
    pdf = Pdf()
    write("endless_page.pdf", document(pdf, [at(0, 0, lit(OLD))], {"F1": body(pdf)}, media="0 0 1 1%s.0" % ("0" * 20)))
    # A field without a form, to the right of the line and as white as the page.
    pdf = Pdf()
    f = body(pdf)
    look = pdf.stream("1 g 0 0 200 40 re f 0 g 150 10 20 20 re f", "/Type /XObject /Subtype /Form /BBox [0 0 200 40]")
    field = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (note) /F 4 /Rect [260 590 460 630] /AP << /N %d 0 R >> >>" % look)
    write("loose_field.pdf", document(pdf, [at(72, 600, lit(OLD))], {"F1": f}, page_extra="/Annots [%d 0 R]" % field))
    pdf = Pdf()
    write("huge_text.pdf", document(pdf, [at(0, 0, lit(OLD), size=20000)], {"F1": body(pdf)}))
    pdf = Pdf()
    f = body(pdf)
    pdf.objs[f - 1] = pdf.objs[f - 1].replace(b" %g " % width(FULL, "y"), b" 5%s " % (b"0" * 14))
    write("endless_line.pdf", document(pdf, [at(72, 600, lit("Invoice daily"))], {"F1": f}))
    # A font with its hinting, in a size that readers draw from small bitmaps.
    pdf = Pdf()
    f = simple(pdf, load(DEJAVU % "DejaVuSans"), name="DejaVuSans")
    write("hinted.pdf", document(pdf, [at(72, 600, lit(OLD), size=11) + "0 g 60 540 300 40 re f 1 g " + at(72, 555, lit("Invoice white 120"), size=11)],
                                 {"F1": f}))
    # Not a quarter turn. Readers round down, to 90.
    pdf = Pdf()
    write("rotate_odd.pdf", document(pdf, [at(72, 600, lit(OLD))], {"F1": body(pdf)}, page_extra="/Rotate 100"))

    pdf = Pdf()
    f = body(pdf)
    flate = next(i for i, o in enumerate(pdf.objs) if b"/Length1" in o)
    pdf.objs[flate] = b"<< /Length 9 /Length1 9 /Filter /FlateDecode >>\nstream\nnot flate\nendstream"
    write("bad_font_stream.pdf", document(pdf, [at(72, 600, lit(OLD))], {"F1": f}))
    write("bad_xref.pdf", plain[:at_] + b"startxref\n12345\n%%EOF\n")
    write("no_trailer.pdf", plain[:plain.rfind(b"xref\n0")])

    for signed, n in ((OLD, "signed.pdf"), (NEW, "signed.want.pdf")):
        pdf = Pdf()
        f = body(pdf)
        sig = pdf.add("<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 100 200 300] /Contents <00112233> >>")
        field = pdf.add("<< /FT /Sig /T (Signature1) /V %d 0 R >>" % sig)
        write(n, document(pdf, [FIRST + at(72, 600, lit(signed))], {"F1": f},
                          catalog="/AcroForm << /SigFlags 3 /Fields [%d 0 R] >>" % field))

    xmp = b"<?xpacket begin='' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x='adobe:ns:meta/'/>" + b" " * 2000
    for name, make in (
            ("metadata_flate", lambda p: "/Metadata %d 0 R" % p.stream(
                zlib.compress(xmp), "/Type /Metadata /Subtype /XML /Filter /FlateDecode")),
            ("metadata_hex", lambda p: "/Metadata %d 0 R" % p.stream(
                xmp.hex() + ">", "/Type /Metadata /Subtype /XML /Filter [/ASCIIHexDecode]")),
            ("empty_stream", lambda p: "/Extra %d 0 R" % p.stream(b"", "/Filter /FlateDecode"))):
        for t, suffix in ((OLD, ".pdf"), (NEW, ".want.pdf")):
            pdf = Pdf()
            f = body(pdf)
            write(name + suffix, document(pdf, [FIRST + at(72, 600, lit(t)) + LAST], {"F1": f}, catalog=make(pdf)))

    end = 72 + sum(width(FULL, c) for c in "Invoice number 12345") * 0.024
    ends = lambda t, y: at(end - sum(width(FULL, c) for c in t) * 0.024, y, lit(t))
    pages("justified", lambda t: ends("Invoice total 120", 600) + at(72, 570, lit("Invoice number 12345"))
          + at(72, 540, lit("Invoice number 12345")), want=False)
    pages("cells", lambda t: at(72, 600, lit("2439")) + at(150, 600, lit("b")) + "138 595 1 30 re f ", want=False)
    # The LaTeX logo: a small raised letter reaching over the one before it.
    def logo(before):
        x, o = 72, ""
        for t, size, up, kern in ((before + "L", 24, 0, -0.36), ("A", 17, 5, -0.15), ("T", 24, 0, -0.16), ("E", 24, -5, -0.12), ("X now", 24, 0, 0)):
            o += "BT /F1 %d Tf %.3f %d Td %s Tj ET\n" % (size, x, 600 + up, lit(t))
            x += sum(width(FULL, c) for c in t) * size / 1000 + kern * 24
        return FIRST + o + LAST
    for t, n in (("Use ", "logo.pdf"), ("I use ", "logo.want.pdf")):
        pdf = Pdf()
        f = body(pdf)
        write(n, document(pdf, [logo(t)], {"F1": f}))

    w = lambda t, size: sum(width(FULL, c) for c in t) * size / 1000
    def runs(y, *parts):  # (text, size, rise), one after the other
        x, o = 72, ""
        for t, size, up in parts:
            o += "BT /F1 %g Tf %.3f %.3f Td %s Tj ET\n" % (size, x, y + up, lit(t))
            x += w(t, size) - (0.2 * size if t.endswith("A") else 0)  # an index reaches under a slanted letter
        return o
    def both(name, old, new):
        pages(name, lambda t: FIRST + (new if t == NEW else old) + LAST)
    both("subscripts", runs(600, ("Use a", 24, 0), ("1", 15, -5), (" and b", 24, 0), ("2", 15, -5), (" now", 24, 0)),
         runs(600, ("Use a", 24, 0), ("1", 15, -5), (" b", 24, 0), ("2", 15, -5), (" now", 24, 0)))
    both("long_subscripts", runs(600, ("Now A", 24, 0), ("n120", 15, -5), ("x B", 24, 0), ("nov12", 15, -5), ("x", 24, 0)),
         runs(600, ("Go A", 24, 0), ("n120", 15, -5), ("x B", 24, 0), ("nov12", 15, -5), ("x", 24, 0)))
    def accented(before):  # the accent is set by itself, a little above its letter
        x = 72 + w(before + "Universit", 24)
        return at(72, 600, lit(before + "Universita now")) + "BT /F1 24 Tf %.3f 604 Td %s Tj ET\n" % (x + (w("a", 24) - w("`", 24)) / 2, lit("`"))
    both("loose_accent", accented(""), accented("I "))
    both("wide_gap", "BT /F1 24 Tf 72 600 Td [(Invoice sum: )-700(total for all)] TJ ET\n",
         "BT /F1 24 Tf 72 600 Td [(Invoice sum: one )-700(total for all)] TJ ET\n")
    both("two_sizes", runs(600, ("Auto ", 24, 0), ("for each one", 17, 0)), runs(600, ("Auto ", 24, 0), ("for all one", 17, 0)))
    both("dagger", runs(600, ("Invoice", 24, 0), ("1", 15, 9)), runs(600, ("Invoice", 24, 0), ("1", 15, 9), (" sum", 24, 0)))
    mid = lambda t, size, y: "BT /F1 %d Tf %.3f %d Td %s Tj ET\n" % (size, 300 - w(t, size) / 2, y, lit(t))
    both("centred", mid("Invoice total", 24, 600) + mid("Invoice number 12345", 15, 575),
         mid("Invoice", 24, 600) + mid("Invoice number 12345", 15, 575))
    restyled(both, runs, w)
    # Lines with something drawn along them, named after whether it belongs to the text.
    line, rows = lambda x0, y, x1, w: "%g w %g %g m %g %g l S " % (w, x0, y, x1, y), []
    for width_, gap in ((0.4, 1.3), (0.5, 2.5), (0.8, 4), (1, 2), (1.3, 3)):
        rows.append(("Mark", lambda y, x, v=width_, g=gap: line(72, y - g, x, v)))
        rows.append(("Mark", lambda y, x, v=width_, g=gap: "72 %g %g %g re f " % (y - g - v / 2, x - 72, v)))
    rows += [("Mark", lambda y, x: line(72, y + 4, x, 0.8)), ("Mark", lambda y, x: "72 %g %g 0.7 re f " % (y + 3.5, x - 72)),
             ("Mark", lambda y, x: "q 0.1 0 0 0.1 0 0 cm %s Q " % line(720, 10 * y - 30, 10 * x, 8)),
             ("Mark", lambda y, x: line(110, y - 2, 140, 0.8)),
             ("Rule", lambda y, x: line(60, y - 7, 400, 0.5)), ("Rule", lambda y, x: line(60, y + 13, 400, 0.8)),
             ("Rule", lambda y, x: "0.8 w 60 %g 200 22 re S " % (y - 6)), ("Rule", lambda y, x: line(x + 40, y - 2, x + 90, 0.8)),
             ("Rule", lambda y, x: "0.9 g 72 %g %g 14 re f 0 g " % (y - 3, x - 72))]
    page = ""
    for i, (kind, draw) in enumerate(rows):
        t, y = "%s number %d" % (kind, 11 + i), 760 - 35 * i
        page += draw(y, 72 + w(t, 13)) + at(72, y, lit(t), size=13)
    pdf = Pdf()
    write("decoration.pdf", document(pdf, [page], {"F1": body(pdf)}))
    # White letters on a dark box that is just wide enough, in a font the viewer supplies.
    pdf = Pdf()
    f = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    write("white_on_box.pdf", document(pdf, ["0.5 0 0 rg 60 590 146 30 re f 1 g BT /F1 24 Tf 72 600 Td (Number:) Tj ET 0 g\n"], {"F1": f}))

    qpdf = shutil.which("qpdf")
    if not qpdf:
        return
    run = lambda *a: subprocess.run([qpdf, *a], check=True)
    src = str(OUT / "plain.pdf")
    run("--object-streams=generate", src, str(OUT / "object_streams.pdf"))
    for n, bits, extra in (("rc4", "128", ["--use-aes=n"]), ("aes128", "128", ["--use-aes=y"]), ("aes256", "256", [])):
        run("--allow-weak-crypto", "--encrypt", "user", "owner", bits, *extra, "--", src, str(OUT / ("enc_%s.pdf" % n)))
    for n in ("rc4", "aes128", "aes256"):
        write("enc_%s_tail.pdf" % n, (OUT / ("enc_%s.pdf" % n)).read_bytes() + b"\n" + b"x" * 5000 + b"\n")
    meta = str(OUT / "metadata_flate.pdf")
    for n, extra in (("", []), ("_clear", ["--cleartext-metadata"])):
        run("--compress-streams=n", "--decode-level=none", "--encrypt", "user", "owner", "256", *extra, "--", meta,
            str(OUT / ("enc_metadata%s.pdf" % n)))
    run("--encrypt", "", "owner", "256", "--modify=none", "--", src, str(OUT / "enc_locked.pdf"))


# ---- Fonts handed to the engine, and files that lack letters --------------------------

def font_change():
    fonts = {"regular": load(LATO % "Regular"), "bold": load(LATO % "Bold"), "black": load(LATO % "Black"),
             "serif": load(DEJAVU % "DejaVuSerif"), "sans": load(DEJAVU % "DejaVuSans"), "nimbus": load(NIMBUS)}
    fonts["fake_name"] = rename(load(LATO % "Bold"), "Lato", "Lato-Regular")
    wide = load(LATO % "Regular")
    for n, (w, l) in list(wide["hmtx"].metrics.items()):
        wide["hmtx"][n] = (w + 60, l)
    fonts["wide"] = wide
    copy = load(LATO % "Regular")
    fonts["q_is_x"] = replace(copy, "Q", lambda c: outline(load(LATO % "Regular"), "X"))
    alien = load(DEJAVU % "DejaVuSans")
    fonts["q_is_alien"] = replace(load(LATO % "Regular"), "Q", lambda c: outline(alien, "R"))
    bits = {"restricted": 2, "preview": 4, "editable": 8, "nosubset": 0x100, "bitmap": 0x200}
    for n, v in bits.items():
        f = load(LATO % "Regular")
        f["OS/2"].fsType = v
        fonts["fs_" + n] = f
    for n, f in fonts.items():
        write("font_%s.%s" % (n, "otf" if n == "nimbus" else "ttf"), data(f))

    have = "Hamburgefonstiv 120"
    for n, v in [("missing_q", 0)] + [("embedded_" + n, v) for n, v in bits.items()]:
        for t, suffix in (("Hamburg fest", ".pdf"), ("Qamburg fest", ".want.pdf")):
            pdf = Pdf()
            f = load(LATO % "Regular", have + ("Q" if "want" in suffix else ""))
            f["OS/2"].fsType = v
            write(n + suffix, document(pdf, [at(72, 640, lit("Hamburgefonstiv 120")) + at(72, 600, lit(t))],
                                       {"F1": simple(pdf, f)}))
    # Letter in the program without a usable code, under each licence.
    for n, v in bits.items():
        pdf = Pdf()
        f = load(LATO % "Regular", ASCII)
        f["OS/2"].fsType = v
        c = Cid(pdf, f, "Hamburg fest")
        write("licence_%s.pdf" % n, document(pdf, [at(72, 600, c.hex("Hamburg fest"))], {"F1": c.ref}))


def main():
    global OUT, FULL
    OUT = Path(sys.argv[1])
    OUT.mkdir(parents=True, exist_ok=True)
    FULL = load(LATO % "Regular", ASCII + "\u00e9")
    traps()
    cff_fonts()
    type1_fonts()
    structure()
    font_change()
    print("%d files" % len(list(OUT.iterdir())))


if __name__ == "__main__":
    main()
