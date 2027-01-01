"""Readers of a PDF that don't go through the engine: poppler, MuPDF, qpdf and PDFium."""
import ctypes as C
import io
import re
import subprocess
import unicodedata
import xml.etree.ElementTree as ET
from collections import Counter
from functools import lru_cache
from pathlib import Path

import numpy as np
from PIL import Image
from scipy.ndimage import binary_dilation, maximum_filter1d, minimum_filter1d

ROOT = Path(__file__).resolve().parents[2]


def run(args, timeout=240):
    return subprocess.run(args, capture_output=True, timeout=timeout)


def fold(text):
    """Ligatures spelt out and hyphen variants joined. Superscripts and the like stay what they are."""
    text = "".join(unicodedata.normalize("NFKC", c) if "\ufb00" <= c <= "\ufb06" else c
                   for c in unicodedata.normalize("NFC", text))
    return re.sub("[\u2010\u2011]", "-", text).replace("\u00ad", "")


def norm(text):
    """Letters only."""
    return "".join(c for c in fold(text) if not c.isspace() and c not in "\u200b\ufeff")


def spaced(text):
    """Like norm, keeping single spaces between words."""
    return " ".join(fold(text).split())


def strip_tag(name):
    return re.sub(r"^[A-Z]{6}\+", "", name or "")


def key(name):
    return re.sub(r"[^a-z0-9]", "", strip_tag(name).lower())


def same_name(a, b):
    a, b = key(a), key(b)
    return bool(a and b) and (a.startswith(b) or b.startswith(a))


def clean_xml(data):
    def ref(m):
        n = int(m.group(1), 16) if m.group(1) else int(m.group(2))
        ok = n in (9, 10, 13) or 32 <= n <= 0xD7FF or 0xE000 <= n <= 0xFFFD or 0x10000 <= n <= 0x10FFFF
        return m.group(0) if ok else "&#xfffd;"

    text = re.sub(r"&#(?:x([0-9a-fA-F]+)|(\d+));", ref, data.decode("utf-8", "replace"))
    return ET.fromstring(re.sub("[\x00-\x08\x0b\x0c\x0e-\x1f\ud800-\udfff\ufffe\uffff]", "\ufffd", text))


class Char:
    """One letter as MuPDF places it."""

    def __init__(self, c, x, y, quad, font, size, color):
        self.c, self.x, self.y, self.quad, self.font, self.size, self.color = c, x, y, quad, font, size, color
        self.adv = float(np.hypot(quad[2] - quad[0], quad[3] - quad[1]))
        self.wide = self.adv  # how far to look for this letter's ink
        self.box = (min(quad[0::2]), min(quad[1::2]), max(quad[0::2]), max(quad[1::2]))


class Token:
    """A word as poppler gives it, or a letter as PDFium does."""

    def __init__(self, text, box):
        self.c, self.box = text, box
        self.x, self.y = (box[0] + box[2]) / 2, (box[1] + box[3]) / 2


@lru_cache(maxsize=1)
def pdfium():
    lib = C.CDLL(str(ROOT / "third_party" / "linux" / "pdfium" / "lib" / "libpdfium.so"))
    pointer, number = C.c_void_p, C.c_int
    for name, result, *args in (
            ("FPDF_LoadDocument", pointer, C.c_char_p, C.c_char_p), ("FPDF_LoadPage", pointer, pointer, number),
            ("FPDFText_LoadPage", pointer, pointer), ("FPDFText_CountChars", number, pointer),
            ("FPDFText_GetUnicode", C.c_uint, pointer, number),
            ("FPDFText_GetCharOrigin", number, pointer, number, pointer, pointer),
            ("FPDFText_ClosePage", None, pointer), ("FPDF_ClosePage", None, pointer),
            ("FPDF_CloseDocument", None, pointer)):
        fn = getattr(lib, name)
        fn.restype, fn.argtypes = result, args
    lib.FPDF_InitLibrary()
    return lib


def pdfium_chars(path, page):
    """(letter, x, y) in PDF user space, in the reading order Chrome copies."""
    lib = pdfium()
    doc = lib.FPDF_LoadDocument(str(path).encode(), None)
    if not doc:
        raise RuntimeError("PDFium can't open the file")
    try:
        p = lib.FPDF_LoadPage(doc, page)
        t = lib.FPDFText_LoadPage(p)
        out, high = [], None
        x, y = C.c_double(), C.c_double()
        for i in range(lib.FPDFText_CountChars(t)):
            u = lib.FPDFText_GetUnicode(t, i)
            lib.FPDFText_GetCharOrigin(t, i, C.byref(x), C.byref(y))
            if 0xD800 <= u < 0xDC00:
                high = u
                continue
            if 0xDC00 <= u < 0xE000 and high:
                u = 0x10000 + ((high - 0xD800) << 10) + (u - 0xDC00)
            high = None
            u = 0x2D if u == 2 else u  # PDFium's mark for a hyphen at the end of a line
            out.append((chr(u) if u < 0x110000 and not 0xD800 <= u < 0xE000 else "\ufffd", x.value, y.value))
        lib.FPDFText_ClosePage(t)
        lib.FPDF_ClosePage(p)
        return out
    finally:
        lib.FPDF_CloseDocument(doc)


class Document:
    """One PDF file and lazily cached readings of it."""

    def __init__(self, path):
        self.path = str(path)
        self.cache = {}
        self.renders = {}

    def memo(self, what, make):
        if what not in self.cache:
            self.cache[what] = make()
        return self.cache[what]

    def info(self):
        def read():
            out = run(["pdfinfo", "-box", "-f", "1", "-l", "100000", self.path]).stdout.decode("utf-8", "replace")
            pages = {}
            for m in re.finditer(r"^Page\s+(\d+) (CropBox|rot):\s+(.*)$", out, re.M):
                p = pages.setdefault(int(m.group(1)) - 1, {})
                if m.group(2) == "rot":
                    p["rot"] = int(m.group(3)) % 360
                else:
                    p["crop"] = [float(v) for v in m.group(3).split()]
            return pages
        return self.memo("info", read)

    def stext(self, page):
        def read():
            r = run(["mutool", "draw", "-q", "-F", "stext", "-o", "-", self.path, str(page + 1)])
            out = []
            for font in clean_xml(r.stdout).iter("font"):
                for ch in font.findall("char"):
                    t = Char(ch.get("c"), float(ch.get("x")), float(ch.get("y")),
                             [float(v) for v in ch.get("quad").split()], strip_tag(font.get("name")),
                             float(font.get("size")), ch.get("color", ""))
                    # MuPDF spells a ligature out, giving all but its first letter no width: keep it one glyph.
                    last = out[-1] if out else None
                    if last and t.adv < 0.02 * t.size and last.font == t.font and not last.c.isspace() and \
                            np.hypot(t.x - last.x, t.y - last.y) - last.adv < 0.2 * t.size:
                        last.c += t.c
                    else:
                        out.append(t)
                        # Some fonts report an advance that reaches well into the next letter.
                        if last and last.font == t.font and last.y - t.y < 0.5 * t.size:
                            gap = float(np.hypot(t.x - last.x, t.y - last.y))
                            if 0.1 * t.size < gap < last.adv:
                                last.wide = gap
            return out
        return self.memo(("stext", page), read)

    def words(self, page):
        def read():
            r = run(["pdftotext", "-cropbox", "-bbox-layout", "-f", str(page + 1), "-l", str(page + 1), self.path, "-"])
            return [Token(w.text or "", tuple(float(w.get(k)) for k in ("xMin", "yMin", "xMax", "yMax")))
                    for w in clean_xml(r.stdout).iter("{http://www.w3.org/1999/xhtml}word")]
        return self.memo(("words", page), read)

    def plain(self, reader, page):
        """Lines of the page's plain text, as copying it would give them."""
        def read():
            if reader == "pdfium":
                text = "".join(c for c, _, _ in pdfium_chars(self.path, page))
            else:
                args = (["pdftotext", "-cropbox", "-f", str(page + 1), "-l", str(page + 1), self.path, "-"]
                        if reader == "poppler" else
                        ["mutool", "draw", "-q", "-F", "txt", "-o", "-", self.path, str(page + 1)])
                text = run(args).stdout.decode("utf-8", "replace")
            return re.split(r"\r\n|\r|\n|\x0c", text)
        return self.memo(("plain", reader, page), read)

    def render(self, engine, page, dpi, gray=False, region=None, cache=False):
        """RGB or gray array. region is x, y, w, h in pixels, poppler only."""
        what = (engine, page, dpi, gray)
        if region is None and what in self.renders:
            return self.renders[what]
        if engine == "mutool":
            args = ["mutool", "draw", "-q", "-F", "pgm" if gray else "ppm", "-c", "gray" if gray else "rgb",
                    "-r", str(dpi), "-o", "-", self.path, str(page + 1)]
        else:
            args = ["pdftoppm", "-cropbox", "-r", str(dpi), "-f", str(page + 1), "-l", str(page + 1)]
            args += ["-gray"] if gray else []
            if region:
                for flag, value in zip(("-x", "-y", "-W", "-H"), region):
                    args += [flag, str(value)]
            args.append(self.path)
        r = run(args)
        if r.stdout[:2] not in (b"P5", b"P6"):
            raise RuntimeError(f"{engine} could not draw page {page + 1}: {r.stderr[-300:].decode('utf-8', 'replace')}")
        img = np.asarray(Image.open(io.BytesIO(r.stdout)))
        if cache and region is None:
            if len(self.renders) > 24:
                self.renders.pop(next(iter(self.renders)))
            self.renders[what] = img
        return img

    def graphics(self, page, dpi):
        """(gray page, pixels that no letter covers), to tell rules and boxes from text."""
        img = self.render("mutool", page, dpi, gray=True, cache=True)

        def mask():
            outside = np.full(img.shape, 255, np.uint8)
            s = dpi / 72
            for t in self.stext(page):
                if t.c.isspace():
                    continue
                ux, uy = t.quad[2] - t.quad[0], t.quad[3] - t.quad[1]
                n = float(np.hypot(ux, uy)) or 1
                ux, uy = ux / n, uy / n
                corners = [(t.x + ux * a + uy * u, t.y + uy * a - ux * u)
                           for a in (-0.05 * t.size, max(t.adv, 0.3 * t.size) + 0.05 * t.size)
                           for u in (-0.28 * t.size, 0.82 * t.size)]
                xs, ys = zip(*corners)
                outside[max(0, int(min(ys) * s)):max(0, int(max(ys) * s) + 1),
                        max(0, int(min(xs) * s)):max(0, int(max(xs) * s) + 1)] = 0
            # Underlines and rules run further than any letter, even where they pass under text.
            sizes = [t.size for t in self.stext(page) if not t.c.isspace()] or [10]
            length = max(3, int(2 * float(np.median(sizes)) * s))
            dark = (np.abs(img.astype(np.int16) - int(np.bincount(img.ravel()).argmax())) > 60).astype(np.uint8)
            rules = maximum_filter1d(minimum_filter1d(dark, length, axis=1), length, axis=1)
            outside[binary_dilation(rules, structure=np.ones((3, 1)))] = 255
            return outside
        return img, self.memo(("mask", page, dpi), mask)

    def page_digests(self):
        def read():
            r = run(["mutool", "draw", "-s", "5", "-r", "30", "-F", "ppm", "-o", "/dev/null", self.path], timeout=600)
            out = (r.stderr + r.stdout).decode("utf-8", "replace")
            return re.findall(r"^page .* \d+ ([0-9a-f]{32})", out, re.M)
        return self.memo("digests", read)

    def check(self):
        """(exit code, qpdf's complaints as a multiset without file names and numbers)."""
        def read():
            r = run(["qpdf", "--check", self.path])
            found = Counter()
            for line in (r.stdout + r.stderr).decode("utf-8", "replace").splitlines():
                if re.search(r"WARNING|ERROR|^qpdf:", line) and "succeeded with warnings" not in line:
                    found[re.sub(r"\d+", "N", line.replace(self.path, ""))] += 1
            return r.returncode, found
        return self.memo("check", read)

    def fonts(self):
        """pdffonts rows without object numbers: name, type, encoding, emb, sub, uni."""
        def read():
            out = run(["pdffonts", self.path]).stdout.decode("utf-8", "replace").splitlines()
            rows = Counter()
            width = len(out[1].split(" ")[0]) if len(out) > 1 else 0
            for line in out[2:]:
                name = line[:width].strip()
                rest = line[max(width, len(name)):]
                m = re.match(r"\s*(.+?)\s{2,}(\S+)\s+(yes|no)\s+(yes|no)\s+(yes|no)\s+\d+\s+\d+", rest)
                if m:
                    rows[(strip_tag(name), *m.groups())] += 1
            return rows
        return self.memo("fonts", read)


class View:
    """Maps PDF user space to displayed points with a top-left origin."""

    def __init__(self, page_info):
        self.x0, self.y0, self.x1, self.y1 = page_info["crop"]
        self.rot = page_info.get("rot", 0)
        w, h = self.x1 - self.x0, self.y1 - self.y0
        self.size = (h, w) if self.rot in (90, 270) else (w, h)

    def point(self, x, y):
        if self.rot == 90:
            return (y - self.y0, x - self.x0)
        if self.rot == 180:
            return (self.x1 - x, y - self.y0)
        if self.rot == 270:
            return (self.y1 - y, self.x1 - x)
        return (x - self.x0, self.y1 - y)

    def vector(self, dx, dy):
        o, p = self.point(0, 0), self.point(dx, dy)
        return (p[0] - o[0], p[1] - o[1])

    def rect(self, r):
        a, b = self.point(r[0], r[1]), self.point(r[2], r[3])
        return (min(a[0], b[0]), min(a[1], b[1]), max(a[0], b[0]), max(a[1], b[1]))
