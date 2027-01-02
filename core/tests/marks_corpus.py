#!/usr/bin/env python3
"""Adds, changes and removes marks on public documents with Quire and checks every
saved file with readers that share no code with it.

usage: marks_corpus.py QUIRE CORPUS_DIR WORK_DIR [ID...]

Needs qpdf, mutool, poppler, openssl, node, Chromium, numpy, scipy and Pillow. Prints
one line per document and one per problem, and writes WORK_DIR/results.json. The PDFs
that Chromium saw and its pictures stay in WORK_DIR/chromium, and the pages with all
marks as poppler and MuPDF draw them in WORK_DIR/pictures.

Nothing of Quire's own checks is used. Where a mark has to be, in the file and in a
picture, is worked out here from the displayed points it was given. In the pictures
  - no pixel beside the marks may differ at all from the page without them,
  - inside, each pixel has to have the colour that follows from the one below it,
  - the ink on the whole and its centre have to be right, which tells whether the
    edges are, as programs smooth these in their own ways.

Five habits of these programs are allowed for, each in the way it was proved with the
same shapes as plain page content or as another kind of annotation:
  - poppler moves the edges of upright lines and boxes to whole pixels, and Chromium
    those of boxes;
  - Chromium draws curves thinner than a pixel a little too pale and no line thinner
    than that, and form fields always on top of marks;
  - poppler draws the sign of a note upright in the page's own space and hung up by the
    corner that is at the top there, as the standard has it, so on a turned page it
    lies on its side and beside its place;
  - MuPDF mixes colours on pages that are made for print in four inks, where yellow on
    grey gets darker than on a screen. There the colours are compared with those of a
    highlight or box without a look, for which it draws its own;
  - MuPDF rounds the colours of a whole page differently once anything on it is
    blended. There the page is compared with one that has an empty blended annotation.
"""
import base64
import collections
import functools
import hashlib
import io
import json
import math
import multiprocessing
import os
import random
import re
import shutil
import subprocess
import sys
import traceback
from pathlib import Path

os.environ.setdefault("OMP_NUM_THREADS", "1")
os.environ.setdefault("OPENBLAS_NUM_THREADS", "1")
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

import numpy as np
from PIL import Image, ImageDraw
from scipy.ndimage import gaussian_filter, map_coordinates, minimum_filter

from corpus_pdf import clean_xml
from corpus_run import find_chromium, page_rect

JOBS = 2
DPI, LONGEST = 110, 1700     # pixels of the longest side, for posters
TOOLS = ("poppler", "mutool")
OK, REFUSED, NEEDS_CONSENT, PERMISSION = 0, "refused", "needs consent", "permission"
REF = re.compile(r"\d+ \d+ R")
KINDS = ("highlight", "underline", "strikeout", "squiggly", "pen", "marker", "line", "arrow", "rectangle", "ellipse", "note", "shape", "jpeg", "rgba")
SUBTYPES = dict(zip(KINDS, ("Highlight", "Underline", "StrikeOut", "Squiggly", "Ink", "Ink", "Line", "Line", "Square", "Circle", "Text", "Stamp", "Stamp", "Stamp")))
CLI = {"pen": "ink", "marker": "ink", "shape": "stamp", "jpeg": "stamp", "rgba": "stamp"}
TEXTUAL, LINED = KINDS[:4], ("underline", "strikeout", "squiggly", "pen", "marker", "line", "arrow", "rectangle", "ellipse")
NOTE = 20
WORDS = ("Käse & Brötchen", "注釈 قصير", "two words (and a bracket) \\", "")


def run(args, timeout=300, **more):
    return subprocess.run([str(a) for a in args], capture_output=True, timeout=timeout, **more)


def text_of(args):
    return run(args).stdout.decode("utf-8", "replace")


def digest(data):
    return hashlib.sha256(data).hexdigest()[:24]


# ---- Files by way of qpdf's JSON ----------------------------------------------

class Pdf:
    def __init__(self, path):
        self.path = Path(path)
        r = run(["qpdf", "--json=2", "--json-stream-data=inline", "--decode-level=none", path])
        self.o, self.data = {}, {}
        for key, item in json.loads(r.stdout, parse_float=str)["qpdf"][1].items():
            if key == "trailer":
                self.trailer = item["value"]
            elif "stream" in item:
                self.o[key[4:]] = item["stream"]["dict"]
                self.data[key[4:]] = base64.b64decode(item["stream"].get("data", ""))
            else:
                self.o[key[4:]] = item["value"]
        self.pages, self.refs = [], []
        self.read_pages(self.v(self.trailer["/Root"])["/Pages"], {})

    def v(self, x):
        for _ in range(20):
            if not isinstance(x, str) or not REF.fullmatch(x):
                return x
            x = self.o.get(x)
        return None

    def numbers(self, x):
        return [float(self.v(n)) for n in self.v(x)]

    def read_pages(self, ref, above):
        node = self.v(ref)
        inherited = {**above, **{k: node[k] for k in ("/MediaBox", "/CropBox", "/Rotate") if k in node}}
        if "/Kids" in node:
            for kid in self.v(node["/Kids"]):
                self.read_pages(kid, inherited)
        else:
            self.pages.append({**inherited, **node})
            self.refs.append(ref)

    def annots(self, page):
        return self.v(self.pages[page].get("/Annots")) or []

    def reach(self, start, seen=None, skip=()):
        """All objects that lead on from a value."""
        seen, todo = set() if seen is None else seen, [start]
        while todo:
            x = todo.pop()
            if isinstance(x, str) and REF.fullmatch(x):
                if x in seen or x in skip or x not in self.o:
                    continue
                seen.add(x)
                x = self.o[x]
            todo += list(x.values()) if isinstance(x, dict) else x if isinstance(x, list) else []
        return seen


def text(o):
    if isinstance(o, str) and o[:2] == "u:":
        return o[2:]
    return bytes.fromhex(o[2:]).decode("latin-1") if isinstance(o, str) and o[:2] == "b:" else None


def differences(a, b, page, names, free=None, gone=(), also=None):
    """Walks both files at once. Nothing may differ but the marks called `names`, which come last on the page, the keys
    `free` of the annotations at these places, those at `gone`, and the keys `also` of these objects of `a`."""
    free, out = free or {}, []
    also = {**(also or {}), **{e: keys for i, keys in free.items() if isinstance(e := a.annots(page)[i], str)}}
    pairs, back, todo = {}, {}, []
    for key in ("/Root", "/Info"):
        todo.append((a.trailer.get(key), b.trailer.get(key), key, frozenset()))
    if {k for k in a.trailer} - {"/Size", "/Prev", "/XRefStm", "/ID", "/Encrypt", "/DocChecksum"} - set(b.trailer) - {"/Type", "/W", "/Index", "/Filter", "/DecodeParms", "/Length"}:
        out.append("the trailer lost a key")
    dead = {x for i in gone if isinstance(x := a.annots(page)[i], str)}
    while todo and len(out) < 6:
        x, y, where, skip = todo.pop()
        x_ref, y_ref = (isinstance(v, str) and bool(REF.fullmatch(v)) for v in (x, y))
        if x_ref and x in a.o:
            skip = skip | frozenset(also.get(x, ()))
            if y_ref:
                if pairs.setdefault(x, y) != y or back.setdefault(y, x) != x:
                    out.append(f"{where}: objects were joined or doubled")
                if (x, "done") in pairs:
                    continue
                pairs[x, "done"] = True
                if (x in a.data) != (y in b.data) or a.data.get(x) != b.data.get(y):
                    out.append(f"{where}: a stream changed")
        x, y = a.v(x), b.v(y)
        if isinstance(x, dict) and isinstance(y, dict):
            for k in sorted(set(x) | set(y)):
                if k in skip or (k == "/Length" and x_ref):
                    continue
                if k == "/Annots" and x_ref and pairs.get(a.refs[page]) == b.refs[page] and a.v(a.refs[page]) is x:
                    old, new = a.v(x.get(k)) or [], b.v(y.get(k)) or []
                    keep = [(i, e) for i, e in enumerate(old) if i not in gone]
                    if len(new) != len(keep) + len(names):
                        out.append(f"{where}: {len(new)} annotations instead of {len(keep) + len(names)}")
                        continue
                    for (i, e), f in zip(keep, new):
                        todo.append((e, f, f"{where}/Annots/{i}", frozenset(free.get(i, ()))))
                    found = [text(b.v(b.v(f).get("/NM"))) for f in new[len(keep):]]
                    if found != list(names):
                        out.append(f"{where}: the marks are {found}")
                else:
                    todo.append((x.get(k), y.get(k), where + k, frozenset()))
        elif isinstance(x, list) and isinstance(y, list) and len(x) == len(y):
            todo += [(v, w, f"{where}/{i}", frozenset()) for i, (v, w) in enumerate(zip(x, y))]
        elif x != y and not (x_ref and x in dead):
            out.append(f"{where}: {str(x)[:40]} became {str(y)[:40]}")
    return out


# ---- Pages and where things are on them ---------------------------------------

class Page:
    def __init__(self, pdf, number):
        self.pdf, self.number = pdf, number
        p = pdf.pages[number]
        media = pdf.numbers(p["/MediaBox"])
        crop = pdf.numbers(p["/CropBox"]) if pdf.v(p.get("/CropBox")) else media
        sides = [(min(b[i], b[i + 2]), max(b[i], b[i + 2])) for b in (media, crop) for i in (0, 1)]
        self.x0, self.x1 = max(sides[0][0], sides[2][0]), min(sides[0][1], sides[2][1])
        self.y0, self.y1 = max(sides[1][0], sides[3][0]), min(sides[1][1], sides[3][1])
        self.turn = (pdf.v(p.get("/Rotate")) or 0) % 360
        self.is_cut = [round(v, 3) for v in media] != [round(v, 3) for v in crop]
        w, h = self.x1 - self.x0, self.y1 - self.y0
        self.size = (h, w) if self.turn % 180 else (w, h)
        self.dpi = min(DPI, int(LONGEST * 72 / max(self.size)))
        self.scale = self.dpi / 72

    def to_page(self, x, y):
        return {0: (self.x0 + x, self.y1 - y), 90: (self.x0 + y, self.y0 + x), 180: (self.x1 - x, self.y0 + y), 270: (self.x1 - y, self.y1 - x)}[self.turn]

    def to_view(self, x, y):
        return {0: (x - self.x0, self.y1 - y), 90: (y - self.y0, x - self.x0), 180: (self.x1 - x, y - self.y0), 270: (self.y1 - y, self.x1 - x)}[self.turn]

    @functools.cached_property
    def words(self):
        """(box as displayed, text, is vertical) of every word that can be seen."""
        n = self.number + 1
        out = []
        for w in clean_xml(run(["pdftotext", "-cropbox", "-bbox", "-f", n, "-l", n, self.pdf.path, "-"]).stdout).iter("{http://www.w3.org/1999/xhtml}word"):
            box = [float(w.get(k)) for k in ("xMin", "yMin", "xMax", "yMax")]
            wide, high, letters = box[2] - box[0], box[3] - box[1], (w.text or "").strip()
            if min(wide, high) >= 4 and max(wide, high) >= 9 and len(letters) > 1 and box[0] >= 1 and box[1] >= 1 and box[2] < self.size[0] - 1 and box[3] < self.size[1] - 1:
                out.append((box, letters, high > 1.5 * wide))
        return out

    def texts(self, path):
        n = self.number + 1
        return {"poppler": text_of(["pdftotext", "-f", n, "-l", n, path, "-"]), "mutool": text_of(["mutool", "draw", "-q", "-F", "txt", "-o", "-", path, n])}

    def hung(self, x, y, k=0, l=0):
        """Where a program that doesn't turn notes along with the page puts one: its corner, and the place of its point k, l."""
        corners = [self.to_page(x + i, y + j) for i, j in ((0, 0), (NOTE, NOTE))]
        px, py = min(c[0] for c in corners), max(c[1] for c in corners)
        u, v = {0: (px - self.x0, self.y1 - py), 90: (py - self.y0, px - self.x0), 180: (self.x1 - px, py - self.y0), 270: (self.y1 - py, self.x1 - px)}[self.turn]
        p = self.to_page(x + k, y + l)
        return (u, v), (u + p[0] - px, v + py - p[1])

    def draw(self, path, tool):
        n = self.number + 1
        r = run(["pdftoppm", "-cropbox", "-r", self.dpi, "-f", n, "-l", n, path] if tool == "poppler" else
                ["mutool", "draw", "-q", "-r", self.dpi, "-F", "ppm", "-c", "rgb", "-o", "-", path, n])
        return np.asarray(Image.open(io.BytesIO(r.stdout)).convert("RGB"))


# ---- Marks --------------------------------------------------------------------

def quad(box):
    x0, y0, x1, y1 = box
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


def sideways(box):
    """The corners of a vertical word: whoever reads it downwards has its top on the right."""
    x0, y0, x1, y1 = box
    return [(x1, y0), (x1, y1), (x0, y1), (x0, y0)]


def test_picture():
    """Quarters in four colours and opacities in a dark frame, so that it shows if it is cut, turned or mirrored."""
    px = np.zeros((80, 120, 4), np.uint8)
    for (rows, columns), color in {(0, 0): (230, 60, 40, 255), (0, 1): (40, 170, 70, 255), (1, 0): (50, 80, 220, 255), (1, 1): (240, 200, 40, 255)}.items():
        px[rows * 40:rows * 40 + 40, columns * 60:columns * 60 + 60] = color
    for edge in (px[:8], px[-8:], px[:, :8], px[:, -8:]):
        edge[:] = (30, 20, 60, 255)
    return px


PICTURE = test_picture()
GLASS = PICTURE.copy()
GLASS[8:40, 60:112, 3], GLASS[40:72, 8:60, 3] = 128, 0
SHAPE = [(0, 0), (60, 0), (60, 12), (16, 12), (16, 40), (0, 40)]  # an L


class Mark:
    def __init__(self, kind, name, points, color=(0, 0, 0), width=2.0, opacity=1.0, lengths=None, words=""):
        self.kind, self.name, self.points, self.color, self.width, self.opacity = kind, name, points, color, width, opacity
        self.lengths, self.words = lengths or [len(points)], words
        self.multiply = kind in ("highlight", "marker")

    def copy(self, **changes):
        out = Mark(self.kind, self.name, list(self.points), self.color, self.width, self.opacity, list(self.lengths), self.words)
        for k, v in changes.items():
            setattr(out, k, v)
        return out

    def moved(self, dx, dy):
        return self.copy(points=[(x + dx, y + dy) for x, y in self.points])

    def box(self):
        xs, ys = zip(*self.points)
        return (xs[0], ys[0], xs[0] + NOTE, ys[0] + NOTE) if self.kind == "note" else (min(xs), min(ys), max(xs), max(ys))

    def at(self):
        out, k = [], 0
        for n in self.lengths if self.kind in ("pen", "marker") else [len(self.points)]:
            out.append(",".join(f"{v:.4f}" for p in self.points[k:k + n] for v in p))
            k += n
        return "at=" + "/".join(out)

    def line(self, verb, page, folder):
        parts = [f"{verb}:{CLI.get(self.kind, self.kind)}" if verb == "add" else verb, f"page={page}", f"id={self.name}", self.at()]
        if self.kind not in ("shape", "jpeg", "rgba") or verb == "add":
            parts += ["color=%02X%02X%02X" % self.color, f"opacity={self.opacity}"]
        if self.kind in LINED:
            parts.append(f"width={self.width}")
        if verb == "add":
            parts += ["author=Tester", "modified=1700000000"] + (["multiply=1"] if self.multiply else [])
            parts += {"shape": ["shape=60x40:" + ",".join(f"{'l' if i else 'm'},{x},{y}" for i, (x, y) in enumerate(SHAPE)) + ",h"],
                      "jpeg": [f"jpeg={folder / 'picture.jpg'}"], "rgba": [f"rgba=120x80:{folder / 'glass.rgba'}"]}.get(self.kind, [])
        return " ".join(parts + [f"text={self.words}"])


def curve(points):
    """What a pen draws through the points, in short pieces: centripetal Catmull-Rom."""
    if len(points) < 3:
        return list(points)
    p = [np.array(q, float) for q in points]
    out = [p[0]]
    for i in range(len(p) - 1):
        a, b = p[i], p[i + 1]
        before, after = p[i - 1] if i else None, p[i + 2] if i + 2 < len(p) else None
        y = math.sqrt(np.hypot(*(b - a)))
        c = e = None
        if before is not None:
            x = math.sqrt(np.hypot(*(a - before)))
            c = (x * x * b - y * y * before + (2 * x * x + 3 * x * y + y * y) * a) / (3 * x * (x + y))
        if after is not None:
            z = math.sqrt(np.hypot(*(after - b)))
            e = (z * z * a - y * y * after + (2 * z * z + 3 * z * y + y * y) * b) / (3 * z * (z + y))
        c = (a + e) / 2 if c is None else c
        e = (b + c) / 2 if e is None else e
        for t in np.linspace(0, 1, 9)[1:]:
            u = 1 - t
            out.append(u ** 3 * a + 3 * u * u * t * c + 3 * u * t * t * e + t ** 3 * b)
    return [tuple(q) for q in out]


class Cover:
    """How much of each pixel a mark covers, in a part of the page's picture, and where it may change anything."""

    def __init__(self, mark, scale, shape, hung=None, thinnest=0, margin=2):
        self.mark, self.scale, self.hung = mark, scale, mark.kind == "note" and hung
        self.pen = max(mark.width, thinnest / scale)
        if self.hung:
            mark = mark.copy(points=[hung(*mark.points[0])[0]])
        reach = (mark.width / 2 if mark.kind in LINED[3:] else 0) + (5 + 3.2 * mark.width if mark.kind == "arrow" else 0)
        b = [v * scale for v in mark.box()]
        r = reach * scale + margin + 2
        self.x, self.y = max(0, int(b[0] - r)), max(0, int(b[1] - r))
        self.w, self.h = max(0, min(shape[1], int(b[2] + r) + 2) - self.x), max(0, min(shape[0], int(b[3] + r) + 2) - self.y)
        xs, ys = np.meshgrid(np.arange(self.w) + self.x + .5, np.arange(self.h) + self.y + .5)
        self.px = xs / scale, ys / scale
        self.part, self.color, self.alpha = None, np.array(mark.color, float), mark.opacity
        far = None
        if mark.kind in ("pen", "marker", "line", "arrow", "rectangle", "ellipse"):
            far = self.distance(self.strokes(mark)) - self.pen / 2
            self.part = np.clip(.5 - far * scale, 0, 1)
        elif mark.kind in TEXTUAL:
            far = np.min([self.outside(mark.points[i:i + 4]) for i in range(0, len(mark.points), 4)], axis=0)
            if mark.kind == "highlight":
                parts = [self.filled(mark.points[i:i + 4]) for i in range(0, len(mark.points), 4)]
                self.part = np.max(parts, axis=0)
                self.core = np.max([minimum_filter(p, 5) for p in parts], axis=0) >= 1  # not where two of them meet
        elif mark.kind == "note":
            x, y = mark.points[0]
            far = self.outside(quad((x, y, x + NOTE, y + NOTE)))
            part = quad((4.5, 3.2, 11, 9))  # of the sheet, where nothing else is drawn
            self.part = self.filled([hung(*self.mark.points[0], k, l)[1] for k, l in part] if self.hung else [(x + k, y + l) for k, l in part])
        else:
            far = self.outside(mark.points)
            self.picture()
        self.zone = far * scale <= margin
        if mark.kind != "highlight" and self.part is not None:
            self.core = minimum_filter(self.part, 5) >= 1

    @staticmethod
    def strokes(m):
        if m.kind in ("pen", "marker"):
            at = 0
            for n in m.lengths:
                yield curve(m.points[at:at + n]) if n > 1 else [m.points[at]] * 2
                at += n
            return
        a, b = m.points
        if m.kind == "rectangle":
            yield quad(m.box()) + [quad(m.box())[0]]
        elif m.kind == "ellipse":
            yield [((a[0] + b[0]) / 2 + abs(b[0] - a[0]) / 2 * math.cos(t), (a[1] + b[1]) / 2 + abs(b[1] - a[1]) / 2 * math.sin(t)) for t in np.linspace(0, 2 * math.pi, 97)]
        else:
            yield [a, b]
        if m.kind == "arrow":
            length = math.dist(a, b)
            reach = min(5 + 3.2 * m.width, max(.7 * length, m.width))
            angle = math.atan2(a[1] - b[1], a[0] - b[0])
            for side in (.49, -.49):
                yield [b, (b[0] + reach * math.cos(angle + side), b[1] + reach * math.sin(angle + side))]

    def distance(self, strokes):
        out = np.full(self.px[0].shape, 1e9)
        for line in strokes:
            for (ax, ay), (bx, by) in zip(line, line[1:]):
                dx, dy = bx - ax, by - ay
                n = dx * dx + dy * dy
                t = np.clip(((self.px[0] - ax) * dx + (self.px[1] - ay) * dy) / n, 0, 1) if n else 0
                out = np.minimum(out, np.hypot(self.px[0] - ax - t * dx, self.px[1] - ay - t * dy))
        return out

    def outside(self, corners):
        """How far a pixel is from a quadrilateral. Negative inside."""
        far = self.distance([corners + corners[:1]])
        return np.where(self.inside(corners, *self.px), -far, far)

    @staticmethod
    def inside(corners, x, y):
        sides = [(b[0] - a[0]) * (y - a[1]) - (b[1] - a[1]) * (x - a[0]) for a, b in zip(corners, corners[1:] + corners[:1])]
        return np.all([s >= 0 for s in sides], axis=0) | np.all([s <= 0 for s in sides], axis=0)

    def polygon(self, points):
        n = 8
        img = Image.new("L", (self.w * n, self.h * n))
        ImageDraw.Draw(img).polygon([((x * self.scale - self.x) * n - .5, (y * self.scale - self.y) * n - .5) for x, y in points], fill=255)
        return np.asarray(img, float).reshape(self.h, n, self.w, n).mean(axis=(1, 3)) / 255

    filled = polygon

    def picture(self):
        m, (o, right, _, down) = self.mark, self.mark.points
        place = lambda u, v: tuple(o[i] + (right[i] - o[i]) * u + (down[i] - o[i]) * v for i in (0, 1))
        if m.kind == "shape":
            self.part = self.polygon([place(x / 60, y / 40) for x, y in SHAPE])
            return
        self.part = self.polygon(m.points)
        a = np.array([[right[0] - o[0], down[0] - o[0]], [right[1] - o[1], down[1] - o[1]]])
        u, v = np.einsum("ij,jkl->ikl", np.linalg.inv(a), np.array([self.px[0] - o[0], self.px[1] - o[1]]))
        px = (PICTURE if m.kind == "jpeg" else GLASS).astype(float)
        row, column = np.clip((v * 80).astype(int), 0, 79), np.clip((u * 120).astype(int), 0, 119)
        self.color, self.alpha = px[row, column, :3], m.opacity * px[row, column, 3] / 255
        # Programs smooth pictures, so next to a change of colour there is no telling.
        pad = max(1, int(3 / 120 * math.dist(o, right) * self.scale + 1.5))
        same = np.ones(self.part.shape, bool)
        for c in range(4):
            low = minimum_filter(px[row, column, c], 2 * pad + 1)
            same &= low == -minimum_filter(-px[row, column, c], 2 * pad + 1)
        self.flat = same

    def cut(self, img):
        return img[self.y:self.y + self.h, self.x:self.x + self.w].astype(float)

    def target(self, below, solid=None):
        """The picture with the mark laid over everything. `solid` is what a program makes of its colour and opacity all over the page."""
        if solid is not None:
            return self.cut(solid)
        a = self.alpha if np.ndim(self.alpha) == 0 else self.alpha[..., None]
        color = below * self.color / 255 if self.mark.multiply else self.color
        return below * (1 - a) + color * a


def judge(cover, before, now, alone, note, tool, solid=None):
    """What is wrong inside one mark. `alone` says which of its pixels no other mark touches. note(name, value) keeps the worst."""
    m, s, out, snaps = cover.mark, cover.scale, [], tool == "poppler"
    old, new = cover.cut(before), cover.cut(now)
    target = cover.target(old, solid)
    way = target - old
    strong = (way ** 2).sum(axis=2)
    seen = np.where(strong > 2500, ((new - old) * way).sum(axis=2) / np.maximum(strong, 1), np.nan)  # the share of ink in each pixel
    if solid is not None:  # of four inks, those that make more than black are cut off, so the clearest colour counts
        with np.errstate(divide="ignore", invalid="ignore"):
            each = np.where(np.abs(way) > 40, (new - old) / way, -np.inf).max(axis=2)
        seen = np.where(np.isfinite(each), each, np.nan)
    if m.kind == "highlight" or m.kind == "marker":
        bright = (new - old)[alone].max(initial=0)
        note("brighter under a highlight", bright)
        if bright > 2:
            out.append(f"text or ground got brighter by {bright:.0f}")
    if m.kind in ("underline", "strikeout", "squiggly"):
        return out + rows(cover, seen, alone, note, tool)
    core = cover.core & alone
    if m.kind in ("jpeg", "rgba"):
        core &= cover.flat
    if core.any():
        off = np.abs(new - target).max(axis=2)[core]
        note(f"{m.kind}: colour off by", off.max())
        # Chromium leaves a row of pixels a little paler where the lines of an arrow's tip meet.
        seam = tool == "chromium" and m.kind == "arrow" and off.max() < 32 and (off > 5).sum() <= 12
        if off.max() > 5 and not seam:
            out.append(f"{int((off > 5).sum())} of {core.sum()} pixels have another colour, by up to {off.max():.0f}")
    elif m.width * s > 6 and m.kind in LINED and alone.mean() > .9:
        out.append("no pixel to judge")
    if m.kind in ("note", "jpeg", "rgba"):
        return out
    if m.kind == "rectangle":
        corners = quad(m.box())
        for name, p, q in zip(("top", "right", "bottom", "left"), corners, corners[1:] + corners[:1]):
            length, room = math.dist(p, q), m.width / 2 + 3 / s
            if length < 4 * m.width + 12 / s:
                continue
            n = ((p[1] - q[1]) / length, (q[0] - p[0]) / length)
            strip = [(a[0] + k * room * n[0], a[1] + k * room * n[1]) for a, k in ((p, -1), (q, -1), (q, 1), (p, 1))]
            out += [f"{name}: {x}" for x in line(cover, seen, alone, strip, cover.pen, (.5, .5), note, tool)]
        return out
    boxes = m.kind == "highlight" and tool != "mutool"
    pieces = [cover.outside(m.points[i:i + 4]) * s <= 2 for i in range(0, len(m.points), 4)] if m.kind == "highlight" else [np.ones(alone.shape, bool)]
    for i, piece in enumerate(pieces):
        if m.kind == "highlight":
            piece = piece & (sum(p.astype(int) for p in pieces) == 1)
        use = alone & piece & np.isfinite(seen)
        want, got = cover.part[use], seen[use]
        if want.sum() < 12 or use[(cover.part > 0) & piece].mean() < .6:
            continue
        edge = ((want > 0) & (want < 1)).sum()
        ratio, slack = got.sum() / want.sum(), .04 + (.5 if boxes else .12) * edge / want.sum()
        note(f"{m.kind}: ink off by, per pixel of edge", abs(got.sum() - want.sum()) / max(edge, 1))
        if abs(ratio - 1) > slack:
            out.append(f"{ratio:.3f} of the ink, {slack:.3f} are normal")
        drift = shift(cover.part, np.where(use, np.nan_to_num(seen), cover.part)) / s
        note(f"{m.kind}: beside its place by, pixels", math.hypot(*drift) * s)
        if (max(np.abs(drift)) * s > .75) if snaps or boxes else (math.hypot(*drift) * s > .3):
            out.append(f"it is off by {drift[0]:.2f}, {drift[1]:.2f} points")
    return out


def shift(a, b):
    """How far b is from a, in pixels, by the slopes of a. Right for less than a pixel, and large for more."""
    a, b = gaussian_filter(a, 1), gaussian_filter(b, 1)
    slopes = np.array([np.gradient(a, axis=1).ravel(), np.gradient(a, axis=0).ravel()])
    return -np.linalg.lstsq(slopes @ slopes.T, slopes @ (b - a).ravel(), rcond=None)[0]


def line(cover, seen, alone, strip, width, between, note, tool):
    """A line that runs along a strip, given by its corners: whether it goes all the way, how wide it is, and where across."""
    m, s, out, snaps = cover.mark, cover.scale, [], tool == "poppler"
    values = np.where(alone, seen, np.nan)
    tl, tr, br, bl = (np.array(p) for p in strip)
    length, height = math.dist(tl, tr), math.dist(tl, bl)
    us = np.linspace(0, 1, max(4, int(length * s)))
    vs = np.linspace(0, 1, max(20, int(height * s * 6)))
    u, v = np.meshgrid(us, vs)
    at = [(tl[k] + (tr[k] - tl[k]) * u + (bl[k] - tl[k]) * v) * s - (cover.x, cover.y)[k] - .5 for k in (1, 0)]
    ink = map_coordinates(np.nan_to_num(values), at, order=1)
    known = map_coordinates(np.isfinite(values).astype(float), at, order=1) > .99
    wide = ink.sum(axis=0) * height / (len(vs) - 1)
    low, high = between
    pad = max(width, 2 / s)
    half = (width / 2 + 1 / s) / height  # nothing of its width may be hidden
    middle = (us * length > pad) & (us * length < length - pad) & known[(vs > low - half) & (vs < high + half)].all(axis=0)
    if middle.sum() < 6:
        return out
    typical, least = np.median(wide[middle]), wide[middle].min()
    want = width * (1.25 if m.kind == "squiggly" else 1)
    wrong = max(typical - want, want * m.width / cover.pen - typical)  # what is thinner than a pixel can be drawn as one
    note(f"{m.kind}: width off by, pixels", wrong * s)
    if wrong * s > (1 if snaps else .2 if m.kind != "squiggly" else .55 if tool == "chromium" else .35) + .05 * want * s:
        out.append(f"the line is {typical:.2f} points wide instead of {width:.2f}")
    if least < .3 * want:
        out.append(f"the line has a gap, {least:.2f} of {want:.2f}")
    centre = (ink[:, middle] * vs[:, None]).sum() / max(ink[:, middle].sum(), 1e-9)
    slack = (.8 if snaps else .25) / s / height
    if low == high:
        note(f"{m.kind}: line beside its place by, pixels", abs(centre - low) * height * s)
    if not low - slack <= centre <= high + slack:
        out.append(f"the line is at {centre:.2f} of {height:.1f} points, not {low:.2f} to {high:.2f}")
    return out


def rows(cover, seen, alone, note, tool):
    """The lines of underlined text and the like."""
    m = cover.mark
    low, high = {"underline": (.75, 1.0), "strikeout": (.5, .7), "squiggly": (.75, 1.0)}[m.kind]
    out, near = [], [cover.outside(m.points[i:i + 4]) * cover.scale <= 2 for i in range(0, len(m.points), 4)]
    for i, piece in enumerate(near):
        # The boxes of words on two lines can overlap. What lies in both says nothing about either.
        others = np.any(near[:i] + near[i + 1:] + [np.zeros(piece.shape, bool)], axis=0)
        out += line(cover, seen, alone & ~others, m.points[4 * i:4 * i + 4], cover.pen, (low, high), note, tool)
    return out


# ---- What is done -------------------------------------------------------------

def unpacked(source, out):
    """The same file without object streams: qpdf ignores updates of some objects inside them."""
    run(["qpdf", "--object-streams=disable", source, out])
    return Pdf(out)


def update(pdf, out, objects):
    """Changes objects of an unpacked file by qpdf alone."""
    def plain(x):
        if isinstance(x, dict):
            return {k: plain(v) for k, v in x.items()}
        if isinstance(x, list):
            return [plain(v) for v in x]
        return float(x) if isinstance(x, str) and re.fullmatch(r"-?\d*\.\d+", x) else x
    script = out.with_suffix(".json")
    script.write_text(json.dumps({"version": 2, "qpdf": [{"jsonversion": 2, "pushedinheritedpageresources": False, "calledgetallpages": False, "maxobjectid": 0}, {f"obj:{k}": plain(v) for k, v in objects.items()}]}))
    r = run(["qpdf", "--static-id", "--object-streams=disable", pdf.path, f"--update-from-json={script}", out])
    script.unlink()
    assert r.returncode in (0, 3), r.stderr


def quire(tool, *args):
    try:
        r = run([tool, *args])
        return json.loads(r.stdout.decode("utf-8", "replace"), strict=False)
    except subprocess.TimeoutExpired:
        return {"status": "hangs", "message": "", "seconds": 300}
    except ValueError:
        return {"status": "crashed", "message": r.stderr.decode("utf-8", "replace")[-300:], "code": r.returncode}


def complaints(path):
    r = run(["qpdf", "--check", path])
    return {re.sub(r"\d+", "N", l.replace(str(path), "")) for l in (r.stdout + r.stderr).decode("utf-8", "replace").splitlines()
            if re.search(r"WARNING|ERROR|^qpdf:", l) and "succeeded with warnings" not in l} | ({f"exit {r.returncode}"} if r.returncode else set())


def signatures(path):
    return re.findall(r"Signature Validation: (.*)", text_of(["pdfsig", "-nocert", path]))


def random_marks(page, names, rng, spread):
    """One mark of each kind. With `spread` each shape gets a part of the page of its own."""
    w, h = page.size
    words = page.words
    vertical = sum(v for _, _, v in words) > len(words) / 2
    words = [x for x in words if x[2] == vertical]
    cells = [(c * w / 3, r * h / 4, (c + 1) * w / 3, (r + 1) * h / 4) for r in range(4) for c in range(3)]
    rng.shuffle(cells)
    unit = min(1, min(w, h) / 400)
    ink = lambda: rng.choice([(224, 48, 32), (31, 79, 216), (20, 130, 60), (192, 16, 96), (128, 32, 192)])
    out = []
    for kind in names:
        line = round(rng.uniform(1, 5), 2)
        if kind in TEXTUAL:
            if words:
                at = rng.randrange(len(words))
                chosen = [b for b, _, _ in words[at:at + rng.randint(1, 4)]]
            else:
                x, y = rng.uniform(.1, .5) * w, rng.uniform(.1, .8) * h
                chosen = [(x, y + k * 16 * unit, x + .3 * w, y + k * 16 * unit + 12 * unit) for k in range(2)]
            points = [p for b in chosen for p in (sideways if vertical else quad)(b)]
            high = min(min(b[3] - b[1], b[2] - b[0]) for b in chosen)
            color = rng.choice([(255, 225, 77), (150, 240, 150), (255, 170, 200), (140, 210, 255)]) if kind == "highlight" else ink()
            out.append(Mark(kind, "", points, color, round(max(.7, .08 * high), 2)))
            continue
        c = cells.pop() if spread else (0, 0, w, h)
        size = (.62 if spread else rng.uniform(.15, .4)) * min(c[2] - c[0], 1.2 * (c[3] - c[1]))
        x = rng.uniform(c[0] + .12 * size, c[2] - 1.15 * size)
        y = rng.uniform(c[1] + .12 * size, c[3] - 1.15 * size)
        at = lambda u, v: (x + u * size, y + v * size)
        box = [at(0, .1), at(1, .7)]
        if kind in ("pen", "marker"):
            wave = [at(t / 40, .45 + .3 * math.sin(t / 40 * 9) * (1 - t / 60)) for t in range(41)]
            loop = [at(.5 + .2 * math.cos(t / 4), .85 + .12 * math.sin(t / 4)) for t in range(24)]
            dot = [at(.95, .9)]
            strokes = [wave, loop, dot] if kind == "pen" else [wave]
            out.append(Mark(kind, "", sum(strokes, []), (255, 150, 30) if kind == "marker" else ink(), line if kind == "pen" else round(14 * unit, 2),
                            .6 if kind == "marker" else 1, [len(s) for s in strokes]))
        elif kind in ("line", "arrow"):
            a = rng.uniform(0, 6.28)
            p, q = at(.5 + .5 * math.cos(a), .5 + .5 * math.sin(a)), at(.5 - .5 * math.cos(a), .5 - .5 * math.sin(a))
            out.append(Mark(kind, "", [p, q], ink(), line))
        elif kind in ("rectangle", "ellipse"):
            out.append(Mark(kind, "", box, ink(), line, rng.choice([1, 1, .5])))
        elif kind == "note":
            out.append(Mark(kind, "", [at(.3, .3)], (255, 214, 10)))
        else:
            a = rng.choice([0, 0, .35, -1.2])
            o, u, v = at(.15, .3), (.7 * math.cos(a), .7 * math.sin(a)), (-.45 * math.sin(a), .45 * math.cos(a))
            if a < 0:
                o = at(.15, .75)
            p = [o] + [(o[0] + k * size, o[1] + l * size) for k, l in (u, (u[0] + v[0], u[1] + v[1]), v)]
            out.append(Mark(kind, "", p, ink(), 2, rng.choice([1, .7])))
    for i, m in enumerate(out):
        m.name, m.words = f"{m.kind}-{i}", rng.choice(WORDS) if m.kind != "note" else WORDS[i % 3]
    return out


def shifted(m, page, rng):
    b, (w, h) = m.box(), page.size
    dx, dy = rng.uniform(-.2, .2) * w, rng.uniform(-.2, .2) * h
    return m.moved(round(min(max(dx, 6 - b[0]), w - 6 - b[2]), 2), round(min(max(dy, 6 - b[1]), h - 6 - b[3]), 2))


def altered(m, page, rng):
    """Another size, colour, width and text."""
    b = m.box()
    k = rng.choice([.6, 1.3]) if b[2] + .3 * (b[2] - b[0]) < page.size[0] and b[3] + .3 * (b[3] - b[1]) < page.size[1] else .7
    points = m.points if m.kind == "note" else [(b[0] + (x - b[0]) * k, b[1] + (y - b[1]) * k) for x, y in m.points]
    out = m.copy(points=points, words="other words")
    if m.kind in LINED:
        out.width = round(m.width * (1 if m.kind in TEXTUAL else 1.5), 2)
    if m.kind in TEXTUAL and m.kind != "highlight":
        out.width = round(max(.5, m.width * k), 2)
    if m.kind not in ("shape", "jpeg", "rgba"):
        out.color = (120, 220, 255) if m.kind == "highlight" else (255, 90, 200) if m.kind == "marker" else (0, 128, 128)
        out.opacity = .8 if m.kind in LINED[3:] else 1
    return out


class Run:
    """One document."""

    def __init__(self, tool, path, work, chrome):
        self.tool, self.path, self.work, self.chrome = tool, path, work, chrome
        self.rows, self.count, self.worst, self.shots = [], collections.Counter(), {}, []
        self.rng = random.Random(path.stem)
        self.pdf = Pdf(path)
        self.complaints, self.signed = complaints(path), signatures(path)
        self.encrypted = re.search(r"^Encrypted:\s+(.*)", text_of(["pdfinfo", path]), re.M)[1]
        self.allow = ()
        Image.fromarray(PICTURE[..., :3]).save(work / "picture.jpg", quality=95, subsampling=0)
        (work / "glass.rgba").write_bytes(GLASS.tobytes())

    def note(self, what, value):
        self.worst[what] = max(self.worst.get(what, 0), round(float(value), 3))

    def apply(self, source, lines, out, name):
        """Lets Quire do it. A row with its answer."""
        out.unlink(missing_ok=True)
        r = quire(self.tool, "marks", source, out, *lines, *self.allow)
        row = {"id": self.path.stem, "op": name, "status": r["status"], "message": r.get("message"), "signature": r.get("signature"), "seconds": r.get("seconds"), "problems": []}
        self.rows.append(row)
        self.count["operations"] += 1
        self.count["changes"] += len(lines)
        if r["status"] != OK:
            row["lines"] = lines
            row["problems"].append(f"not saved, {r['status']}: {r.get('message')}")
            if out.exists():
                row["problems"].append("a refused result was left behind")
        return row

    def compare(self, row, out, page, marks, source, free=None, gone=(), also=None):
        """Everything but the pictures. `marks` are those that are new since the original."""
        bad = row["problems"].append
        now = Pdf(out)
        if new := complaints(out) - self.complaints:
            bad(f"qpdf complains: {sorted(new)[:2]}")
        for d in differences(self.pdf, now, page.number, [m.name for m in marks], free, gone, also):
            bad("another object changed: " + d)
        if row["signature"] == "kept":
            self.count["files continued behind a signature"] += 1
            if not out.read_bytes().startswith(source.read_bytes()):
                bad("the signed part changed")
            if signatures(out) != self.signed:
                bad(f"pdfsig says {signatures(out)}")
        elif extra := set(now.o) - now.reach(now.trailer) - {k for k in now.o if isinstance(now.o[k], dict) and now.o[k].get("/Type") in ("/ObjStm", "/XRef")}:
            bad(f"{len(extra)} objects belong to nothing")
        if re.search(r"^Encrypted:\s+(.*)", text_of(["pdfinfo", out]), re.M)[1] != self.encrypted:
            bad("its protection changed")
        for m, a in zip(marks, now.annots(page.number)[-len(marks):] if marks else []):
            for p in self.in_file(now, now.v(a), page, m):
                bad(f"{m.name}: {p}")
        old = self.texts(page)
        for tool, t in page.texts(out).items():
            if t != old[tool]:
                bad(f"{tool} extracts another text")
        return now

    @functools.lru_cache(maxsize=4)
    def texts(self, page):
        return page.texts(self.path)

    @functools.lru_cache(maxsize=6)
    def original(self, page, tool):
        return page.draw(self.path, tool)

    def control(self, page, note, more):
        """The page as MuPDF draws it with one more annotation, which qpdf puts there."""
        pdf = unpacked(self.path, self.work / "unpacked.pdf")
        out, top = self.work / "control.pdf", max(int(k.split()[0]) for k in pdf.o)
        ref, mine = pdf.refs[page.number], f"{top + 1} 0 R"
        update(pdf, out, {ref: {"value": {**pdf.v(ref), "/Annots": [*pdf.annots(page.number), mine]}}, mine: {"value": {"/Type": "/Annot", "/F": 4, **note(f"{top + 2} 0 R")}},
                          **{f"{top + 2} 0 R": x for x in more}})
        assert len(Pdf(out).annots(page.number)) == len(pdf.annots(page.number)) + 1
        return page.draw(out, "mutool")

    @functools.lru_cache(maxsize=6)
    def blended(self, page):
        """With one that shows nothing, but is blended with the page."""
        x, y = page.to_page(10, 10)
        return self.control(page, lambda look: {"/Subtype": "/Stamp", "/Rect": [x - 5, y - 5, x + 5, y + 5], "/AP": {"/N": look}},
                            [{"stream": {"data": "", "dict": {"/Type": "/XObject", "/Subtype": "/Form", "/BBox": [0, 0, 9, 9], "/Resources": {"/ExtGState": {"/G": {"/BM": "/Multiply"}}}}}}])

    @functools.lru_cache(maxsize=6)
    def solid(self, page, color, opacity, multiply):
        """With a highlight or a filled box all over the page for which MuPDF has to make a look."""
        a, b, c, d = page.x0 - 9, page.y0 - 9, page.x1 + 9, page.y1 + 9  # its own edges stay outside
        color = [v / 255 for v in color]
        kind = {"/Subtype": "/Highlight", "/QuadPoints": [a, d, c, d, a, b, c, b]} if multiply else {"/Subtype": "/Square", "/IC": color}
        return self.control(page, lambda _: {**kind, "/Rect": [a, b, c, d], "/C": color, "/CA": opacity}, [])

    def in_file(self, pdf, a, page, m):
        """An annotation against what was asked for."""
        v = lambda k: pdf.v(a.get(k))
        near = lambda x, y, by=.011: len(x) == len(y) and all(abs(p - q) <= by for p, q in zip(x, y))
        place = lambda points: [c for p in points for c in page.to_page(*p)]
        want = {"/Subtype": "/" + SUBTYPES[m.kind], "/Type": "/Annot", "/F": 4}
        yield from (f"{k} is {v(k)}" for k in want if v(k) != want[k])
        if (text(v("/Contents")) or "") != m.words or text(v("/T")) != "Tester" or text(v("/NM")) != m.name:
            yield f"its words are {v('/Contents')}"
        if text(v("/M")) != "D:20231114221320Z":
            yield f"its date is {v('/M')}"
        if a.get("/P") != pdf.refs[page.number]:
            yield "it belongs to another page"
        rect = pdf.numbers(a["/Rect"])
        b = m.box()
        if m.kind in ("pen", "marker"):  # the curve can go a little further than its points
            xs, ys = zip(*[q for line in Cover.strokes(m) for q in line])
            b = (min(xs), min(ys), max(xs), max(ys))
        corners = [page.to_page(b[0], b[1]), page.to_page(b[2], b[3])]
        if not all(rect[i] - .01 <= c[i] <= rect[i + 2] + .01 for c in corners for i in (0, 1)) and m.kind not in TEXTUAL[1:]:
            yield f"its rectangle {rect} doesn't hold {corners}"
        room = 1.6 + (m.width / 2 if m.kind in LINED else 0) + (5 + 3.2 * m.width if m.kind == "arrow" else 0)
        low, high = (f(c[0] for c in corners) for f in (min, max)), (f(c[1] for c in corners) for f in (min, max))
        (x0, x1), (y0, y1) = low, high
        if rect[0] < x0 - room or rect[1] < y0 - room or rect[2] > x1 + room or rect[3] > y1 + room:
            yield f"its rectangle {rect} is larger than {corners}"
        if m.kind in TEXTUAL:
            p = [q for i in range(0, len(m.points), 4) for q in (m.points[i], m.points[i + 1], m.points[i + 3], m.points[i + 2])]
            if not near(pdf.numbers(a["/QuadPoints"]), place(p)):
                yield "other corners"
        if m.kind in ("pen", "marker"):
            at = 0
            strokes = v("/InkList")
            if len(strokes) != len(m.lengths):
                yield "another number of strokes"
            for n, s in zip(m.lengths, strokes):
                if not near(pdf.numbers(s), place(m.points[at:at + n])):
                    yield "other points"
                at += n
        if m.kind in ("line", "arrow"):
            if not near(pdf.numbers(a["/L"]), place(m.points)):
                yield "other ends"
            if (v("/LE") or ["/None", "/None"]) != ["/None", "/OpenArrow" if m.kind == "arrow" else "/None"]:
                yield f"its ends are {v('/LE')}"
        if m.kind in ("rectangle", "ellipse"):
            d = pdf.numbers(a["/RD"])
            if not near([rect[0] + d[0], rect[1] + d[1], rect[2] - d[2], rect[3] - d[3]], [x0, y0, x1, y1], .02):
                yield "another frame"
        if m.kind not in ("jpeg", "rgba") and not near(pdf.numbers(a["/C"]), [c / 255 for c in m.color], .0021):
            yield f"its colour is {v('/C')}"
        if not near([float(v("/CA") or 1)], [m.opacity], .0001):
            yield f"its opacity is {v('/CA')}"
        if m.kind in LINED and not near([float(pdf.v(v("/BS")["/W"]))], [m.width], .001):
            yield f"its width is {v('/BS')}"
        if pdf.v((v("/AP") or {}).get("/N")) is None:
            yield "it has no look"

    def look(self, row, out, page, marks, save=None):
        for tool in TOOLS:
            before, now = self.original(page, tool), page.draw(out, tool)
            if tool == "mutool" and any(m.multiply or m.kind == "rgba" for m in marks):
                before = self.blended(page)
            if save and marks:
                Image.fromarray(now).save(save / f"{self.path.stem}-{page.number + 1}-{tool}.png")
            row["problems"] += [f"{tool}: {p}" for p in self.pictures(before, now, marks, page.scale, self.note_for(tool), tool, page.hung if tool == "poppler" and page.turn else None,
                                                                          (lambda m: self.solid(page, m.color, m.opacity, m.multiply)) if tool == "mutool" else None)]
            self.count[f"pictures compared, {tool}"] += 1

    def note_for(self, tool):
        return lambda what, value: self.note(f"{tool}, {what}", value)

    @staticmethod
    def pictures(before, now, marks, scale, note, tool, hung=None, own=None, over=None):
        if before.shape != now.shape:
            return [f"the page has another size, {before.shape} and {now.shape}"]
        out, covers = [], [Cover(m, scale, before.shape, hung, tool == "chromium") for m in marks]
        zones = np.zeros(before.shape[:2], np.uint8)
        for c in covers:
            zones[c.y:c.y + c.h, c.x:c.x + c.w] += c.zone
        off = np.abs(before.astype(np.int16) - now.astype(np.int16)).max(axis=2)
        off[zones > 0] = 0
        note("difference beside the marks", off.max())
        if off.any():
            ys, xs = np.nonzero(off)
            out.append(f"{len(xs)} pixels differ beside the marks by up to {off.max()}, in {xs.min() / scale:.0f},{ys.min() / scale:.0f} to {xs.max() / scale:.0f},{ys.max() / scale:.0f}")
        for c in covers:
            alone = c.zone & (zones[c.y:c.y + c.h, c.x:c.x + c.w] == 1)
            if over is not None:
                alone &= ~over[c.y:c.y + c.h, c.x:c.x + c.w]
            if alone.sum() < .3 * c.zone.sum():
                continue
            found = judge(c, before, now, alone, note, tool)
            if found and own and c.mark.kind not in ("jpeg", "rgba"):
                found = judge(c, before, now, alone, lambda *_: None, tool, own(c.mark)) and found
            out += [f"{c.mark.name}: {p}" for p in found]
        return out

    # ---- The life of some marks -----------------------------------------------

    def life(self, page, marks, name, all_at_once):
        """Add, move, alter, remove. Every file is checked against the original."""
        files = [self.path] + [self.work / f"{k}.pdf" for k in ("added", "moved", "altered", "removed")]
        where = f"p{page.number + 1} {name}"
        moved = [shifted(m, page, self.rng) for m in marks]
        other = [altered(m, page, self.rng) for m in moved]
        steps = (("add", marks), ("move", moved), ("alter", other), ("remove", []))
        for i, (verb, want) in enumerate(steps):
            if verb == "add":
                lines = [m.line("add", page.number, self.work) for m in want]
            elif verb == "move":
                lines = [f"change page={page.number} id={m.name} {m.at()}" for m in want]
            elif verb == "alter":
                lines = [m.line("change", page.number, self.work) for m in want]
            else:
                lines = [f"remove page={page.number} id={m.name}" for m in marks]
            out = files[i + 1]
            row = self.apply(files[i], lines, out, f"{where}, {verb}")
            if row["status"] != OK:
                return
            self.count[f"saved: {verb}"] += 1
            self.compare(row, out, page, want, files[i])
            self.look(row, out, page, want, self.chrome.parent / "pictures" if all_at_once and verb == "add" else None)
            if all_at_once or self.rng.random() < .2:
                again = self.work / "again.pdf"
                quire(self.tool, "marks", files[i], again, *lines, *self.allow)
                self.count["made twice"] += 1
                if not again.exists() or again.read_bytes() != out.read_bytes():
                    row["problems"].append("the same changes gave another file")
            if all_at_once and verb == "add":
                kept = self.chrome / f"{self.path.stem}-{page.number + 1}.pdf"
                shutil.copy(out, kept)
                self.shots.append((kept, self.path, page, want, row))
            if row["problems"]:
                row["marks"] = [vars(m) for m in want]
                shutil.copy(out, self.chrome.parent / "flagged" / f"{self.path.stem} {row['op']}.pdf".replace(" ", "_").replace(",", ""))

    def consent(self, page):
        """Signed files have to ask first, and restricted ones to refuse."""
        line = Mark("line", "x", [(20, 20), (80, 60)]).line("add", page.number, self.work)
        permissions = re.search(r"addNotes:(\w+)", self.encrypted)
        state = quire(self.tool, "marks", self.path, 0)
        out = self.work / "asked.pdf"
        out.unlink(missing_ok=True)
        r = quire(self.tool, "marks", self.path, out, line)
        row = {"id": self.path.stem, "op": "without consent", "status": r["status"], "message": r.get("message"), "problems": []}
        allowed = not permissions or permissions[1] == "yes"
        if not allowed:
            self.count["refused: the author forbids marks"] += 1
            if r["status"] == OK or out.exists() or state["can_mark"] or "author" not in r["message"]:
                row["problems"].append("marks were allowed")
        elif state["signature"] == "broken":
            self.count["refused: asks for consent first"] += 1
            self.allow = ("--allow", "signature")
            if r["status"] == OK or out.exists() or not r["message"]:
                row["problems"].append("nobody was asked")
        else:
            if self.signed and state["signature"] != "kept":
                row["problems"].append("its signature wasn't noticed")
            return True
        self.rows.append(row)
        return allowed

    def foreign(self, page):
        """Marks that were there already: each one is moved, recoloured and removed."""
        listed = quire(self.tool, "marks", self.path, page.number)["marks"]
        marked = [i for i, a in enumerate(self.pdf.annots(page.number)) if (self.pdf.v(a) or {}).get("/Subtype") not in (None, "/Link", "/Widget", "/Popup")]
        if not marked or len(marked) != len(listed):
            if listed or marked:
                self.rows.append({"id": self.path.stem, "op": "foreign", "status": "", "problems": [f"{len(listed)} of {len(marked)} marks are listed"]})
            return
        for i, m in zip(marked, listed):
            entries = self.pdf.annots(page.number)
            windows = [k for k, e in enumerate(entries) if (d := self.pdf.v(e) or {}).get("/Subtype") == "/Popup" and d.get("/Parent") == entries[i]]
            p = list(zip(m["points"][::2], m["points"][1::2]))
            for verb, line, free in (
                    ("move", "at=" + ",".join(f"{x + 9},{y + 5}" for x, y in p), {"/Rect", "/QuadPoints", "/NM", "/M"}),
                    ("recolour", "color=00C0FF opacity=1", {"/C", "/CA", "/AP", "/Rect", "/NM", "/M", "/AS"}), ("remove", None, None)):
                out = self.work / "foreign.pdf"
                row = self.apply(self.path, [f"change page={page.number} id={m['id']} {line}" if line else f"remove page={page.number} id={m['id']}"], out, f"p{page.number + 1} foreign {i}, {verb}")
                if row["status"] != OK:
                    continue
                self.count["saved: foreign"] += 1
                now = self.compare(row, out, page, [], self.path, {i: free, **({k: {"/Rect"} for k in windows} if verb == "move" else {})} if line else None, () if line else (i, *windows))
                if verb == "move":
                    want = [c for q in (p[0], p[1], p[3], p[2]) for c in page.to_page(q[0] + 9, q[1] + 5)]
                    got = now.numbers(now.v(now.annots(page.number)[i])["/QuadPoints"])[:8]
                    if max(min(math.dist(a, b) for b in zip(want[::2], want[1::2])) for a in zip(got[::2], got[1::2])) > .02:
                        row["problems"].append("it is in another place")
                zone = m["bounds"] if verb != "move" else [m["bounds"][0], m["bounds"][1], m["bounds"][2] + 9, m["bounds"][3] + 5]
                for tool in TOOLS:
                    off = np.abs(self.original(page, tool).astype(np.int16) - page.draw(out, tool)).max(axis=2)
                    x0, y0, x1, y1 = (int(v * page.scale) for v in zone)
                    inside = off[max(0, y0 - 2):y1 + 4, max(0, x0 - 2):x1 + 4]
                    if not inside.any():
                        row["problems"].append(f"{tool}: nothing changed")
                    inside[:] = 0
                    if off.any():
                        row["problems"].append(f"{tool}: {(off > 0).sum()} pixels differ elsewhere")
                    self.count[f"pictures compared, {tool}"] += 1

    def all(self):
        n = len(self.pdf.pages)
        if not self.consent(Page(self.pdf, 0)):
            return
        pages = [Page(self.pdf, i) for i in range(n)]
        special = [p for p in pages if p.turn or p.is_cut or re.search("scan|ocr", self.path.stem)]
        chosen = {p.number: p for p in [pages[0], pages[n // 3], pages[2 * n // 3], pages[-1], *special]}
        alone = self.rng.choice(sorted(chosen))
        for i in sorted(chosen):
            page = chosen[i]
            self.count["pages"] += 1
            self.count["pages turned, cut or scanned"] += page in special
            self.foreign(page)
            self.life(page, random_marks(page, KINDS, self.rng, True), "all", True)
            if i == alone:
                for kind in KINDS:
                    self.life(page, random_marks(page, [kind], self.rng, False), kind, False)


def document(job):
    tool, path, work = job
    mine = work / str(os.getpid())
    mine.mkdir(exist_ok=True)
    try:
        r = Run(tool, path, mine, work / "chromium")
        r.all()
        return path.stem, r.rows, r.count, r.worst, [(str(a), str(b), p.number, p.size, m, row["op"]) for a, b, p, m, row in r.shots]
    except Exception:  # don't let one odd file end the run
        return path.stem, [{"id": path.stem, "op": "the check itself", "status": "", "problems": [traceback.format_exc()[-700:]]}], collections.Counter(), {}, []


# ---- Files that the corpus doesn't have ----------------------------------------

def sign(source, out, folder):
    """An approval signature, as most programs make it, by openssl."""
    pdf = unpacked(source, folder / "unpacked.pdf")
    plain = folder / "unsigned.pdf"
    top = max(int(k.split()[0]) for k in pdf.o)
    value, field = f"{top + 1} 0 R", f"{top + 2} 0 R"
    root = {**pdf.v(pdf.trailer["/Root"]), "/AcroForm": {"/Fields": [field], "/SigFlags": 3}}
    page = {**pdf.v(pdf.refs[0])}
    page["/Annots"] = [*pdf.annots(0), field]
    hole = 8000
    new = {value: {"value": {"/Type": "/Sig", "/Filter": "/Adobe.PPKLite", "/SubFilter": "/adbe.pkcs7.detached", "/ByteRange": [0, 1111111111, 1111111112, 1111111113], "/Contents": "b:" + "00" * hole}},
           field: {"value": {"/Type": "/Annot", "/Subtype": "/Widget", "/FT": "/Sig", "/T": "u:Signature", "/F": 132, "/Rect": [0, 0, 0, 0], "/V": value, "/P": pdf.refs[0]}},
           pdf.trailer["/Root"]: {"value": root}, pdf.refs[0]: {"value": page}}
    update(pdf, plain, new)
    data = plain.read_bytes()
    start = data.index(b"<" + b"0" * 2 * hole)
    end = start + 2 * hole + 2
    ranges = re.search(rb"/ByteRange \[ 0 1111111111 1111111112 1111111113 \]", data)
    text_ = f"/ByteRange [ 0 {start} {end} {len(data) - end} ]".encode().ljust(len(ranges[0]))
    data = data[:ranges.start()] + text_ + data[ranges.end():]
    (folder / "signed.bin").write_bytes(data[:start] + data[end:])
    key, cert = folder / "key.pem", folder / "cert.pem"
    if not cert.exists():
        run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "3650", "-subj", "/CN=Test"])
    cms = run(["openssl", "cms", "-sign", "-binary", "-in", folder / "signed.bin", "-signer", cert, "-inkey", key, "-outform", "DER", "-md", "sha256"]).stdout
    assert 0 < len(cms) <= hole
    out.write_bytes(data[:start + 1] + cms.hex().encode().ljust(2 * hole, b"0") + data[end - 1:])
    assert signatures(out) == ["Signature is Valid."], signatures(out)


def turned(source, out, turn, crop):
    """The same file with every page turned and cut by qpdf, as few public files are."""
    pdf = unpacked(source, out.with_suffix(".unpacked"))
    objects = {}
    for ref, p in zip(pdf.refs, pdf.pages):
        x0, y0, x1, y1 = pdf.numbers(p["/MediaBox"])
        objects[ref] = {"value": {**pdf.v(ref), "/Rotate": turn, **({"/CropBox": [x0 + 31.5, y0 + 47.25, x1 - 22.75, y1 - 60]} if crop else {})}}
    update(pdf, out, objects)
    pdf.path.unlink()
    assert all(p["/Rotate"] == turn for p in Pdf(out).pages)


def derived(files, folder):
    folder.mkdir()
    tools = folder / "tools"
    tools.mkdir()
    by_name = {f.stem: f for f in files}
    for stem, turn, crop in (("arxiv-resnet-pdftex", 180, False), ("newsletter-prince", 270, True), ("google-docs-sample", 90, True), ("japanese-vertical-luatex", 180, True),
                             ("bitcoin-paper-openoffice", 270, False), ("pages-poems", 0, True)):
        if stem in by_name:
            turned(by_name[stem], folder / f"turned-{turn}{'-cut' if crop else ''}-{stem}.pdf", turn, crop)
    for stem in ("bitcoin-paper-openoffice", "google-docs-sample", "bids-award-rotated", "irs-1040-1913-distiller", "arxiv-adam-pdftex-type3"):
        if stem in by_name:
            sign(by_name[stem], folder / f"signed-{stem}.pdf", tools)
    shutil.rmtree(tools)
    return sorted(folder.glob("*.pdf"))


FOREIGN = [  # a kind and its keys; @n stands for the n-th of them
    "/Highlight /Rect [70 690 250 712] /C [1 1 0] /QuadPoints [72 710 248 710 72 692 248 692] /Contents (marked) /RC (<p>marked</p>) /T (Ann) /NM (first) /Popup @1 /M (D:20200101120000+01'00')",
    "/Popup /Rect [400 600 550 700] /Parent @0 /Contents (marked) /Open true",
    "/Text /Rect [70 690 90 710] /Contents (a reply) /T (Bob) /IRT @0 /Popup @3",
    "/Popup /Rect [400 500 550 600] /Parent @2",
    "/Text /F 2 /Rect [70 690 90 710] /Contents (a reply to the reply) /T (Ann) /IRT @2",
    "/Text /F 2 /Rect [70 690 90 710] /IRT @0 /State (Accepted) /StateModel (Review) /T (Bob)",
    "/Hologram /Rect [300 690 360 720] /Depth 3 /Secret << /Deep [1.50 (x) /Y] >>",
    "/FreeText /Rect [70 600 200 630] /DA (/Helv 12 Tf 0 0 1 rg) /Contents (typed by hand) /AP << /N @form >>",
    "/Polygon /Rect [220 600 300 640] /Vertices [222 602 298 602 260 638] /C [1 0 0] /IC [1 .8 .8] /AP << /N @form >>",
    "/Square /Rect [320 600 400 640] /C [0 .5 0] /BS << /W 2 >> /RD [1 1 1 1] /Contents (a frame)",
    "/Link /Rect [70 540 200 556] /A << /S /URI /URI (https://example.com) >>",
    "/Ink /Rect [220 540 300 580] /C [0 0 1] /InkList [[222 542 260 578 298 542]] /BS << /W 2 >> /Custom (kept)",
    "/Stamp /Rect [320 540 400 580] /Name /Approved /AP << /N @form >>",
    "/FileAttachment /Rect [420 540 434 558] /Contents (a file) /FS << /Type /Filespec /F (a.txt) >>",
    "/Caret /Rect [450 540 460 552] /C [0 0 1] /AP << /N @form >>",
    "/Square /F 132 /Rect [70 480 130 510] /C [1 0 0] /NM (locked)",
    "/Line /Rect [220 470 320 510] /L [222 472 318 508] /LE [/Circle /ClosedArrow] /C [1 0 0] /AP << /N @form >>",
]


def write(out, body):
    data, places = b"%PDF-1.7\n", []
    for n, b in enumerate(body, 1):
        places.append(len(data))
        data += f"{n} 0 obj\n".encode() + b + b"\nendobj\n"
    xref = len(data)
    data += f"xref\n0 {len(body) + 1}\n0000000000 65535 f \n".encode() + b"".join(f"{at:010} 00000 n \n".encode() for at in places)
    out.write_bytes(data + f"trailer\n<< /Size {len(body) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())


def make_foreign(out):
    """A page with all sorts of annotations by others, and a second page that shows one of them too."""
    first = 10
    ref = lambda s: re.sub(r"@(\d+)", lambda m: f"{first + int(m[1])} 0 R", s).replace("@form", "8 0 R")
    words = b"BT /F1 14 Tf 72 695 Td (Words that somebody marked, and some more) Tj 0 -40 Td (Another line of plain words on this page) Tj ET"
    look = b"1 0 0 RG 2 w 2 2 36 16 re S 0 0 1 rg 10 5 10 5 re f"
    stream = lambda d, extra="": f"<< {extra} /Length {len(d)} >>\nstream\n".encode() + d + b"\nendstream"
    everyone = " ".join(f"{first + i} 0 R" for i in range(len(FOREIGN)))
    body = {1: b"<< /Type /Catalog /Pages 2 0 R >>", 2: b"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
            3: f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R /Resources 6 0 R /Annots [{everyone} null << /Type /Annot /Subtype /Circle /Rect [420 600 480 640] /C [0 0 1] /Contents (written in the list) >>] >>".encode(),
            4: f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R /Resources 6 0 R /Annots [{first + 6} 0 R] >>".encode(),
            5: stream(words), 6: b"<< /Font << /F1 7 0 R >> >>", 7: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            8: stream(look, "/Type /XObject /Subtype /Form /BBox [0 0 40 20] /Resources << >>"), 9: b"null"}
    for i, a in enumerate(FOREIGN):
        body[first + i] = f"<< /Type /Annot {'' if '/F ' in a else '/F 4'} /P 3 0 R /Subtype {ref(a)} >>".encode()
    write(out, [body[n] for n in sorted(body)])


def foreign_cases(tool, work):
    """Each annotation of the made-up page is moved, rewritten and removed. Only what belongs to it may change."""
    path, rows = work / "foreign.pdf", []
    make_foreign(path)
    mine = work / "foreign"
    mine.mkdir()
    r = Run(tool, path, mine, work / "chromium")
    page = Page(r.pdf, 0)
    listed = {(m["subtype"], m["text"]): m for m in quire(tool, "marks", path, 0)["marks"]}
    names = {i: re.match(r"/(\w+)", a)[1] for i, a in enumerate(FOREIGN)}
    names[18] = "Circle"
    hidden = {1, 3, 4, 5, 10}
    stays = {6, 15}                      # unknown, and locked
    family = {0: {0, 1, 2, 3, 4, 5}, 2: {2, 3, 4}}
    rows_at = {}
    for i, subtype in names.items():
        found = [m for (s, t), m in listed.items() if s == subtype and (subtype != "Square" or (m["id"] == "locked") == (i == 15)) and (subtype != "Text" or (t == "a reply") == (i == 2))]
        if (len(found) == 0) != (i in hidden):
            rows.append({"id": "foreign", "op": f"list {subtype} {i}", "status": "", "problems": ["it is" + (" not" if not found else "") + " listed"]})
        if found and i not in hidden:
            rows_at[i] = found[0]
    if rows_at[0]["replies"] != 2:
        rows.append({"id": "foreign", "op": "replies", "status": "", "problems": [f"{rows_at[0]['replies']} replies are counted"]})
    for i, m in rows_at.items():
        p = list(zip(m["points"][::2], m["points"][1::2]))
        parts = [0, *np.cumsum(m["lengths"])] if m["lengths"] else [0, len(p)]
        at = "/".join(",".join(f"{x + 12},{y + 8}" for x, y in p[a:b]) for a, b in zip(parts, parts[1:]))
        moves = {"/Rect", "/QuadPoints", "/InkList", "/Vertices", "/L", "/CL", "/NM", "/M"}
        windows = {f"{10 + w} 0 R": {"/Rect", "/Contents", "/RC"} for w in {0: [1], 2: [3]}.get(i, [])}
        for verb, line in (("move", f"at={at}"), ("rewrite", "text=changed"), ("remove", None)):
            out = mine / "out.pdf"
            out.unlink(missing_ok=True)
            row = r.apply(path, [f"change page=0 id={m['id']} {line}" if line else f"remove page=0 id={m['id']}"], out, f"{names[i]} {i}, {verb}")
            letter = {"move": "m", "rewrite": "w", "remove": "d"}[verb]
            if i in stays or (verb == "rewrite" and names[i] == "FreeText"):
                row["problems"] = ["it was changed"] if row["status"] == OK or letter in m["can"] else []
                r.count["refused: locked, unknown or typed text"] += 1
                continue
            if row["status"] != OK:
                continue
            r.count["saved: made-up annotations"] += 1
            gone = family.get(i, {i}) if verb == "remove" else ()
            free = {i: moves if verb == "move" else {"/Contents", "/RC", "/NM", "/M"}} if line else None
            r.compare(row, out, page, [], path, free, gone, windows if line else None)
            now = page.draw(out, "poppler")
            off = np.abs(r.original(page, "poppler").astype(np.int16) - now).max(axis=2)
            b = [v * page.scale for v in m["bounds"]]
            icon = 5 if names[i] == "Text" else 0  # its own sign is larger than the rectangle
            off[int(b[1]) - 3:int(b[3] + (8 + icon) * page.scale) + 4, int(b[0]) - 3:int(b[2] + (12 + icon) * page.scale) + 4] = 0
            if i == 0:
                off[:] = 0  # its window and its answers are drawn by some programs
            if off.any():
                row["problems"].append(f"poppler: {(off > 0).sum()} pixels differ elsewhere")
    return rows + r.rows, r.count


# ---- Chromium -----------------------------------------------------------------

def sheet(size, out):
    """A page of this size with diamonds all over it, to see where the viewer puts the points of such a page."""
    w, h = size
    step = [w / 6, h / 6]
    r = min(step) / 4
    data = b"".join(f"{x} {y - r} m {x + r} {y} l {x} {y + r} l {x - r} {y} l f\n".encode() for x in np.arange(.5, 6) * step[0] for y in np.arange(.5, 6) * step[1])
    body = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>", f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {w} {h}] /Contents 4 0 R /Resources << >> >>".encode(),
            f"<< /Length {len(data)} >>\nstream\n".encode() + data + b"\nendstream"]
    write(out, body)


def placed(size, shot):
    """The offset of a page in a screenshot and its scale, across and down, found with the sheet for its size."""
    left, top, high = page_rect(shot, size[0] / size[1])
    gray = np.asarray(Image.fromarray(shot).convert("L")).astype(float)
    fit = np.array([[left - 1, high / size[1]], [top - 1, high / size[1]]])
    w, h = size
    step = [w / 6, h / 6]
    r = min(step) / 4
    for _ in range(4):
        rows = [[], []]
        for x in np.arange(.5, 6) * step[0]:
            for y in np.arange(.5, 6) * step[1]:
                u, v = fit[0] @ [1, x], fit[1] @ [1, y]
                k = int(r * fit[0, 1] * 1.4)
                b = gray[int(v) - k:int(v) + k + 1, int(u) - k:int(u) + k + 1]
                ys, xs = np.mgrid[int(v) - k:int(v) + k + 1, int(u) - k:int(u) + k + 1] + .5
                ink = 255 - b
                rows[0].append((x, (ink * xs).sum() / ink.sum()))
                rows[1].append((y, (ink * ys).sum() / ink.sum()))
        fit = np.array([np.polyfit(*zip(*p), 1)[::-1] for p in rows])
    far = max(abs(q - fit[i] @ [1, p]) for i in (0, 1) for p, q in rows[i])
    assert far < .15, f"the sheet isn't understood, {far}"
    return fit


def chromium(shots, folder):
    """Screenshots of Chrome's own viewer, before and after."""
    browser, jobs = find_chromium(), {}
    sizes = {tuple(s[3]): f"sheet-{i}" for i, s in enumerate(shots)}
    for size, name in sizes.items():
        sheet(size, folder / (name + ".pdf"))
        jobs[name] = {"id": name, "file": str(folder / (name + ".pdf")), "page": 0, "out": str(folder / (name + ".png"))}
    for after, before, page, _, _, _ in shots:
        stem = Path(after).stem
        for name, file in ((stem + "-before", before), (stem + "-after", after)):
            # The page alone, or its neighbours would be in the picture too.
            run(["qpdf", file, "--pages", ".", page + 1, "--", folder / (name + ".pdf")])
            jobs[name] = {"id": name, "file": str(folder / (name + ".pdf")), "page": 0, "out": str(folder / (name + ".png"))}
    jobs, done = list(jobs.values()), {}
    for at in range(0, len(jobs), 40):
        r = run(["node", Path(__file__).with_name("corpus_chrome.js"), browser], timeout=1800, input="".join(json.dumps(j) + "\n" for j in jobs[at:at + 40]).encode(), env=dict(os.environ, TMPDIR=str(folder)))
        done.update({d["id"]: d for d in map(json.loads, r.stdout.decode().splitlines())})
        print(f"chromium {min(at + 40, len(jobs))}/{len(jobs)}", flush=True)
    return compare_shots(shots, folder, sizes)


def compare_shots(shots, folder, sizes):
    rows, worst = [], {}
    shot = lambda name: np.asarray(Image.open(folder / (name + ".png")).convert("RGB"))
    for after, before, number, size, marks, op in shots:
        stem = Path(after).stem
        row = {"id": stem, "op": op + ", Chromium", "status": "drawn", "problems": []}
        rows.append(row)
        try:
            fit, x, y = placed(size, shot(sizes[tuple(size)])), shot(stem + "-before"), shot(stem + "-after")
        except (OSError, AssertionError) as e:
            row["problems"].append(f"no picture, {e}")
            continue
        scale = fit[0, 1]
        marks = [m.copy(points=[tuple((fit[k, 0] + fit[k, 1] * p[k]) / scale for k in (0, 1)) for p in m.points]) for m in marks]
        over, page = np.zeros(x.shape[:2], bool), Page(Pdf(before), number)
        for a in page.pdf.annots(number):
            a = page.pdf.v(a)
            if isinstance(a, dict) and a.get("/Subtype") == "/Widget":
                b = page.pdf.numbers(a["/Rect"])
                corners = [page.to_view(b[i], b[j]) for i, j in ((0, 1), (2, 3))]
                (x0, x1), (y0, y1) = (sorted(fit[k] @ [1, c[k]] for c in corners) for k in (0, 1))
                over[max(0, int(y0) - 3):int(y1) + 4, max(0, int(x0) - 3):int(x1) + 4] = True
        note = lambda what, value: worst.__setitem__("chromium, " + what, max(worst.get("chromium, " + what, 0), round(float(value), 3)))
        row["problems"] += Run.pictures(x, y, marks, scale, note, "chromium", over=over)
    return rows, worst


def main():
    tool, corpus, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
    shutil.rmtree(work, ignore_errors=True)
    for folder in ("chromium", "pictures", "flagged"):
        (work / folder).mkdir(parents=True)
    files = sorted(corpus.glob("*.pdf"))
    before = {f: digest(f.read_bytes()) for f in files}
    chosen = [f for f in files + derived(files, work / "derived") if len(sys.argv) < 5 or f.stem in sys.argv[4:]]
    results, total, worst, shots = [], collections.Counter(), {}, []

    def report(name, rows):
        results.extend(rows)
        bad = [r for r in rows if r["problems"]]
        print("FAIL" if bad else "ok  ", name, len(rows), flush=True)
        for r in bad:
            for p in r["problems"][:6]:
                print(f"     {r['op']}: {p}", flush=True)

    with multiprocessing.Pool(JOBS, maxtasksperchild=6) as pool:
        for name, rows, count, off, seen in pool.imap_unordered(document, [(tool, f, work) for f in chosen]):
            total.update(count)
            shots += seen
            for k, v in off.items():
                worst[k] = max(worst.get(k, 0), v)
            report(name, rows)
    if len(sys.argv) < 5 or "foreign" in sys.argv[4:]:
        rows, count = foreign_cases(tool, work)
        total.update(count)
        report("foreign", rows)
    store = lambda: (work / "results.json").write_text(json.dumps({"results": results, "counts": total, "worst": worst}, indent=1, ensure_ascii=False))
    store()
    rows, off = chromium(sorted(shots, key=lambda s: s[0]), work / "chromium")
    worst.update(off)
    total["pictures compared, chromium"] = len(rows)
    report("chromium", rows)
    store()
    changed = [f.name for f in files if digest(f.read_bytes()) != before[f]]
    saved = [r for r in results if r["status"] == OK]
    print(f"{len(chosen)} documents, {total['operations']} operations, {len(saved)} saved, {sum(bool(r['problems']) for r in results)} with problems")
    print("not saved:", dict(collections.Counter(f"{r['status']}: {r.get('message')}" for r in results if r["status"] not in (OK, "", "drawn"))))
    for k in sorted(total):
        print(f"{k}: {total[k]}")
    for k in sorted(worst):
        print(f"worst {k}: {worst[k]}")
    times = sorted(r["seconds"] for r in saved if r.get("seconds"))
    if times:
        print(f"seconds per operation: median {times[len(times) // 2]:.3f}, 95% {times[int(len(times) * .95)]:.3f}, longest {times[-1]:.3f}")
    print("sources changed:", changed or "none")
    return 1 if changed or any(r["problems"] for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
