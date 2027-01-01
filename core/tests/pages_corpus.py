#!/usr/bin/env python3
"""Rearranges, extracts, splits and merges public documents with Quire and
checks the results with readers that share no code with it.

usage: pages_corpus.py QUIRE CORPUS_DIR WORK_DIR [ID...]

Needs qpdf, mutool, poppler, numpy. Prints one line per document and one per
problem, and writes WORK_DIR/results.json. Nothing of Quire's own checks is used:
what a result should hold is worked out here from `qpdf --json` of the sources.

Every page of every result is compared. Pages that are turned or cropped are
compared with a copy of the source in which qpdf changed only /Rotate and
/CropBox, and that has to match exactly too. Tolerance is needed only to see that
they are also turned the right way and cut in the right place: programs draw
letters a little differently sideways, so there the pictures are averaged first.
"""
import base64
import collections
import functools
import hashlib
import json
import multiprocessing
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

import numpy as np

JOBS = 3
DPI = 72                # one pixel per point, so that crops fall on whole pixels
PARTNERS = (1, 17)      # which of the next documents to merge and to interleave with
LONG = 30               # documents with more pages are turned once instead of three times, to save time
LONGEST_STACK = 40      # pages taken from each document when interleaving
REF = re.compile(r"\d+ \d+ R")
OWN = ("/P", "/Parent", "/Popup", "/IRT", "/Kids", "/Dest", "/A", "/AA", "/AP", "/StructParent", "/T", "/Pg", "/Data")

MUTOOL_SCRIPT = """
var d = Document.openDocument(scriptArgs[0]), out = [];
for (var i = 0; i < d.countPages(); i++) {
  var p = d.loadPage(i), links = p.getLinks(), fields = p.getWidgets(), l = [], f = [];
  for (var k = 0; k < links.length; k++) {
    var u = links[k].getURI(), to = u.charAt(0) == "#" ? d.resolveLink(u) : u;
    l.push([links[k].getBounds(), to]);
  }
  for (var k = 0; k < fields.length; k++) f.push([fields[k].getFieldType(), fields[k].getValue()]);
  out.push({label: p.getLabel(), links: l, fields: f});
}
print(JSON.stringify(out));
"""


def run(args, timeout=900):
    return subprocess.run([str(a) for a in args], capture_output=True, timeout=timeout)


def text_of(args):
    return run(args).stdout.decode("utf-8", "replace")


def digest(data):
    return hashlib.sha256(data).hexdigest()[:24]


def bare(s):
    return "".join(s.split())


def rounded(o):
    if isinstance(o, float):
        return round(o, 2)
    if isinstance(o, (list, tuple)):
        return [rounded(x) for x in o]
    return o


# ---- Reading a PDF by way of qpdf's JSON --------------------------------------

def string(o):
    if isinstance(o, str) and o[:2] == "u:":
        return o[2:]
    if isinstance(o, str) and o[:2] == "b:":
        return bytes.fromhex(o[2:]).decode("latin-1")
    return None


def roman(n):
    out = ""
    for value, letters in ((1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"), (50, "l"),
                           (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")):
        out += letters * (n // value)
        n %= value
    return out


class Pdf:
    def __init__(self, path):
        self.path = Path(path)
        r = run(["qpdf", "--json=2", "--json-stream-data=inline", "--decode-level=generalized", path])
        self.o, self.data = {}, {}
        for key, item in json.loads(r.stdout)["qpdf"][1].items():
            if key == "trailer":
                self.trailer = item["value"]
            elif "stream" in item:
                self.o[key[4:]] = item["stream"]["dict"]
                self.data[key[4:]] = base64.b64decode(item["stream"].get("data", ""))
            else:
                self.o[key[4:]] = item["value"]
        self.hash = {k: digest(v) for k, v in self.data.items()}
        self.root = self.v(self.trailer["/Root"])
        self.pages, self.refs = [], []
        self.read_pages(self.root["/Pages"], {})
        self.at = {r: i for i, r in reversed(list(enumerate(self.refs)))}
        self.named = {k[1:]: d for k, d in (self.v(self.root.get("/Dests")) or {}).items()}
        self.named.update(self.names("/Dests"))
        self.annots = [[a for a in self.v(p.get("/Annots")) or [] if isinstance(self.v(a), dict)] for p in self.pages]

    def v(self, x):
        for _ in range(20):
            if not isinstance(x, str) or not REF.fullmatch(x):
                return x
            x = self.o.get(x)
        return None

    def get(self, x, *keys):
        x = self.v(x)
        for k in keys:
            x = self.v(x.get(k)) if isinstance(x, dict) else None
        return x

    def listed(self, x):
        v = self.v(x)
        return v if isinstance(v, list) else [] if v is None else [x]

    def read_pages(self, ref, above):
        node = self.v(ref)
        inherited = {**above, **{k: node[k] for k in ("/Resources", "/MediaBox", "/CropBox", "/Rotate") if k in node}}
        if "/Kids" in node:
            for kid in self.v(node["/Kids"]):
                self.read_pages(kid, inherited)
        else:
            self.pages.append({**inherited, **node})
            self.refs.append(ref)

    def tree(self, node, key):
        node = self.v(node)
        if isinstance(node, dict):
            entries = self.v(node.get(key)) or []
            yield from zip(entries[::2], entries[1::2])
            for kid in self.v(node.get("/Kids")) or []:
                yield from self.tree(kid, key)

    def names(self, key):
        return {string(self.v(k)): d for k, d in self.tree(self.get(self.root, "/Names", key), "/Names")}

    def place(self, d):
        """The page of a destination and the rest of it, or None."""
        for _ in range(9):
            d = self.v(d)
            if isinstance(d, dict):
                d = d.get("/D")
            elif isinstance(d, list) and d:
                page = d[0] if isinstance(d[0], int) else self.at.get(d[0])
                return (page, rounded(d[1:])) if page is not None and page < len(self.pages) else None
            elif isinstance(d, str):
                d = self.named.get(string(d) if string(d) is not None else d[1:])
            else:
                return None
        return None

    def target(self, holder):
        """Where a link or outline entry leads: a page, something else, or nowhere."""
        if self.v(holder.get("/Dest")) is not None:
            return self.place(holder["/Dest"])
        action = self.v(holder.get("/A"))
        if not isinstance(action, dict):
            return None
        if action.get("/S") == "/GoTo":
            return self.place(action.get("/D"))
        return ("action", self.plain(action))

    def plain(self, x, depth=0):
        """A value with everything below it, without the numbers of objects."""
        if isinstance(x, str) and REF.fullmatch(x) and x in self.hash:
            return "stream " + self.hash[x]
        x = self.v(x)
        if depth > 6:
            return "..."
        if isinstance(x, dict):
            return {k: self.plain(w, depth + 1) for k, w in sorted(x.items()) if k not in OWN}
        if isinstance(x, list):
            return [self.plain(w, depth + 1) for w in x]
        return string(x) if string(x) is not None else rounded(x)

    def strings(self, x, seen=None):
        """All text in a value, but not what belongs to other pages, fields and tags."""
        seen = set() if seen is None else seen
        if isinstance(x, str) and REF.fullmatch(x):
            if x in seen:
                return
            seen.add(x)
        x = self.v(x)
        if isinstance(x, dict):
            for k, w in x.items():
                if k not in OWN or k == "/T":
                    yield from self.strings(w, seen)
        elif isinstance(x, list):
            for w in x:
                yield from self.strings(w, seen)
        elif string(x):
            yield string(x)

    def view_of(self, a, page):
        """An annotation without what may change: where it leads, and the name of its field."""
        d = self.v(a)
        out = {k: self.plain(w) for k, w in d.items() if k not in OWN}
        if isinstance(out.get("/DA"), str):  # the font can get another name; value_of looks at the font itself
            out["/DA"] = re.sub(r"/\S+(?=\s+[\d.]+\s+Tf)", "/Font", out["/DA"])
        out["looks"] = self.plain(self.v(d.get("/AP")))
        out["friends"] = [self.annots[page].index(d[k]) if d.get(k) in self.annots[page] else k in d for k in ("/Popup", "/IRT")]
        return json.dumps(out, sort_keys=True)

    @functools.cached_property
    def labels(self):
        ranges = sorted((self.v(k), self.v(r)) for k, r in self.tree(self.root.get("/PageLabels"), "/Nums")) if "/PageLabels" in self.root else []
        if not ranges:
            return None
        out = []
        for i in range(len(self.pages)):
            start, r = ([x for x in ranges if x[0] <= i] or [(0, {})])[-1]
            n = (self.v(r.get("/St")) or 1) + i - start
            letter = chr(97 + (n - 1) % 26) * ((n - 1) // 26 + 1)
            out.append((string(self.v(r.get("/P"))) or "") + {"/D": str(n), "/r": roman(n), "/R": roman(n).upper(),
                                                             "/a": letter, "/A": letter.upper()}.get(r.get("/S"), ""))
        return out

    @functools.cached_property
    def outline(self):
        out = []

        def level(parent, depth):
            ref, previous, shown = self.get(parent, "/First"), None, 0
            ref = self.v(parent).get("/First")
            while ref and depth < 60:
                e = self.v(ref)
                row = {"depth": depth, "title": string(self.v(e.get("/Title"))), "to": self.target(e), "pages": set(), "sound": e.get("/Prev") == previous}
                out.append(row)
                at = len(out)
                below = level(ref, depth + 1)
                row["below"] = at, len(out)
                row["pages"] = {x["to"][0] for x in out[at - 1:] if x["to"] and x["to"][0] != "action"}
                count = self.v(e.get("/Count")) or 0
                row["sound"] &= abs(count) == below
                shown += 1 + max(count, 0)
                previous, ref = ref, e.get("/Next")
            if out:
                out[-1]["sound"] &= self.v(parent).get("/Last") == previous
            return shown

        if isinstance(self.get(self.root, "/Outlines"), dict):
            level(self.root["/Outlines"], 0)
        return out

    @functools.cached_property
    def fields(self):
        """Every end of the tree of fields, with what it inherits."""
        out, seen = [], set()

        def walk(ref, name, above, parent):
            f = self.v(ref)
            if not isinstance(f, dict) or ref in seen:
                return
            seen.add(ref)
            part = string(self.v(f.get("/T")))
            name = name if part is None else f"{name}.{part}" if name else part
            now = {**above, **{k: f[k] for k in ("/FT", "/V", "/DV", "/Ff", "/DA", "/Q", "/MaxLen", "/Opt", "/TU", "/TM") if k in f}}
            kids = [k for k in self.listed(f.get("/Kids")) if isinstance(self.v(k), dict)]
            deeper = [k for k in kids if "/T" in self.v(k)]
            sound = parent is None or f.get("/Parent") == parent
            if not deeper:
                widgets = kids or ([ref] if f.get("/Subtype") == "/Widget" else [])
                sound &= all(self.v(k).get("/Parent") == ref for k in kids)
                seen.update(kids)
                out.append({"name": name, "widgets": widgets, "values": now, "sound": sound, "ref": ref})
            for k in deeper:
                walk(k, name, now, ref)

        form = self.get(self.root, "/AcroForm")
        if isinstance(form, dict):
            for f in self.listed(form.get("/Fields")):
                walk(f, "", {k: form[k] for k in ("/DA", "/Q") if k in form}, None)
        return out

    @functools.cached_property
    def field_by_widget(self):
        return {w: f for f in self.fields for w in f["widgets"]}

    def font_of(self, field):
        """The font that the text of a field is written in."""
        m = re.search(r"/(\S+)\s+[\d.]+\s+Tf", string(self.v(field["values"].get("/DA"))) or "")
        f = self.get(self.root, "/AcroForm", "/DR", "/Font", "/" + m[1]) if m else None
        return f and (f.get("/BaseFont"), f.get("/Subtype"), self.plain(f.get("/Encoding")), self.plain(f.get("/FontDescriptor")))

    def value_of(self, field):
        look = re.sub(r"/\S+(?=\s+[\d.]+\s+Tf)", "/Font", string(self.v(field["values"].get("/DA"))) or "")
        rest = {k: self.plain(w) for k, w in field["values"].items() if k != "/DA" and not (k == "/Q" and self.v(w) == 0)}
        return json.dumps([rest, look, self.font_of(field)], sort_keys=True)

    @functools.cached_property
    def tags(self):
        """Elements in reading order; which of them each piece of marked content belongs to."""
        elements, marks, notes = [], {}, {}
        root = self.get(self.root, "/StructTreeRoot")
        roles = self.get(root, "/RoleMap") or {}

        def role(s):
            for _ in range(9):
                if s not in roles:
                    break
                s = self.v(roles[s])
            return s

        def walk(ref, page, path, language, parent):
            e = self.v(ref)
            page = self.at.get(e.get("/Pg"), page) if e.get("/Pg") else page
            language = string(self.v(e.get("/Lang"))) or language
            path = path + (role(e.get("/S")),)
            row = {"ref": ref, "pages": set(), "path": path, "lang": language, "sound": e.get("/P") == parent,
                   "text": {k: string(self.v(e.get(k))) for k in ("/ActualText", "/Alt", "/E", "/T", "/ID") if string(self.v(e.get(k)))}}
            elements.append(row)
            at = len(elements)
            for k in self.listed(e.get("/K")):
                d = self.v(k)
                if isinstance(d, int):
                    row["pages"].add(page)
                    marks.setdefault((page, d), []).append(row)
                elif isinstance(d, dict) and "/S" in d:
                    if k not in known and len(path) < 300:
                        known.add(k)
                        walk(k, page, path, language, ref)
                elif isinstance(d, dict):
                    there = self.at.get(d["/Pg"]) if d.get("/Pg") else page
                    if "/Obj" in d:
                        notes[d["/Obj"]] = row
                        there = where.get(d["/Obj"], there)
                    else:
                        marks.setdefault((there, d.get("/MCID"), "form" if "/Stm" in d else ""), []).append(row)
                    row["pages"].add(there)
            for below in elements[at:]:
                row["pages"] |= below["pages"]

        where = {a: i for i, page in enumerate(self.annots) for a in page}
        known = set()
        if isinstance(root, dict):
            for k in self.listed(root.get("/K")):
                walk(k, None, (), string(self.v(self.root.get("/Lang"))), self.root["/StructTreeRoot"])
        return elements, marks, notes

    @functools.cached_property
    def layers(self):
        p = self.get(self.root, "/OCProperties")
        d = self.get(p, "/D") or {}
        on, off = self.listed(d.get("/ON")), self.listed(d.get("/OFF"))
        starts = d.get("/BaseState") != "/OFF"
        return [(g, string(self.get(g, "/Name")), g not in off if starts else g in on) for g in self.listed((p or {}).get("/OCGs"))]

    @functools.cached_property
    def layer_pages(self):
        """The pages that lead to each layer in any way, not counting what other pages lead to."""
        out = {g: set() for g, _, _ in self.layers}
        for i, page in enumerate(self.pages if out else []):
            todo, seen = [v for k, v in page.items() if k != "/Parent"], set(self.refs)
            while todo:
                x = todo.pop()
                if isinstance(x, str) and REF.fullmatch(x):
                    if x in seen:
                        continue
                    seen.add(x)
                    x = self.v(x)
                todo += list(x.values()) if isinstance(x, dict) else x if isinstance(x, list) else []
            for g in out:
                if g in seen:
                    out[g].add(i)
        return out

    def drawn(self, page):
        """Pictures, forms, patterns and fonts that a page mentions, whether or not it shows them."""
        found, todo = set(), [(self.listed(self.pages[page].get("/Contents")), self.pages[page].get("/Resources"))]
        for a in self.annots[page]:
            for look in (self.get(a, "/AP") or {}).values():
                inner = self.v(look)
                streams = [look] if isinstance(look, str) and look in self.data else list(inner.values()) if isinstance(inner, dict) else []
                streams = [s for s in streams if isinstance(s, str) and s in self.data]
                found.update(streams)
                todo += [([s], self.get(s, "/Resources") or self.pages[page].get("/Resources")) for s in streams]
        done = set()
        while todo:
            streams, resources = todo.pop()
            text = b"\n".join(self.data.get(s, b"") for s in streams)
            mentioned = {m.decode("latin-1") for m in re.findall(rb"/[^\s/<>\[\]()%{}]+", text)}
            for category in ("/XObject", "/Font", "/Pattern", "/ExtGState", "/Shading", "/ColorSpace", "/Properties"):
                for name, x in (self.get(resources, category) or {}).items():
                    if name not in mentioned or (str(x), str(resources)) in done:
                        continue
                    done.add((str(x), str(resources)))
                    inside = [x]
                    if category == "/Font":
                        d = self.v(x) or {}
                        inside += [self.get(d, "/CharProcs") and g for g in (self.get(d, "/CharProcs") or {}).values()]
                        todo.append((inside[1:], d.get("/Resources") or resources))
                        inside += [w for h in [d, *map(self.v, self.listed(d.get("/DescendantFonts")))]
                                   for w in [h.get("/ToUnicode"), *(self.get(h, "/FontDescriptor") or {}).values()]]
                    elif category == "/ExtGState":
                        inside.append((self.get(x, "/SMask") or {}).get("/G") if isinstance(self.get(x, "/SMask"), dict) else None)
                    for s in inside:
                        if isinstance(s, str) and s in self.data:
                            found.add(s)
                            found.update(self.v(s)[k] for k in ("/SMask", "/Mask") if self.v(s).get(k) in self.data)
                            if category != "/Font":
                                todo.append(([s], self.v(s).get("/Resources") or resources))
        return found


# ---- What other programs make of a file ---------------------------------------

def pictures(path, tool):
    args = ["pdftoppm", "-cropbox", "-r", DPI, path] if tool == "poppler" else ["mutool", "draw", "-q", "-r", DPI, "-F", "ppm", "-o", "-", path]
    data, at, out = run(args).stdout, 0, []
    while at < len(data):
        m = re.compile(rb"P6\s(?:#.*\n)*(\d+)\s(\d+)\s255\s").match(data, at)
        w, h = int(m[1]), int(m[2])
        out.append(np.frombuffer(data, np.uint8, w * h * 3, m.end()).reshape(h, w, 3))
        at = m.end() + w * h * 3
    return out


class Look:
    """Pictures and texts of all pages."""

    def __init__(self, path):
        self.path = path
        self.hashes, self.text = {}, {}
        for tool in ("poppler", "mutool"):
            self.hashes[tool] = [digest(repr(p.shape).encode() + p.tobytes()) for p in pictures(path, tool)]
        self.text["poppler"] = text_of(["pdftotext", "-enc", "UTF-8", path, "-"]).split("\f")[:-1]
        # One file per page, as some fonts give mutool a form feed for a letter.
        with tempfile.TemporaryDirectory() as folder:
            run(["mutool", "draw", "-q", "-F", "txt", "-o", folder + "/%d", path])
            files = sorted(Path(folder).iterdir(), key=lambda f: int(f.name))
            self.text["mutool"] = [f.read_bytes().decode("utf-8", "replace") for f in files]


def boxes(path):
    out = collections.defaultdict(dict)
    for line in text_of(["pdfinfo", "-box", "-l", 9999, path]).splitlines():
        if m := re.match(r"Page\s+(\d+) (rot|MediaBox|CropBox):\s+(.*)", line):
            out[int(m[1]) - 1][m[2]] = [float(x) for x in m[3].split()]
    return out


def destinations(path):
    """Page, place and name of every named destination, as poppler finds them."""
    rows = re.findall(r'^\s*(\d+) \[(.*?)\] "(.*)"$', text_of(["pdfinfo", "-dests", path]), re.M)
    return [(int(p) - 1, " ".join(rest.split()), name) for p, rest, name in rows]


def mutool_outline(path):
    """(title, where) of each entry, with names of destinations resolved by poppler's list."""
    return re.findall(r'^.\t*\s*"(.*)"\t(.*)$', text_of(["mutool", "show", path, "outline"]), re.M)


def complaints(path):
    """Kinds of faults that the readers complain about."""
    out = set()
    for args in (["mutool", "draw", "-q", "-F", "txt", "-o", "/dev/null", path], ["pdftotext", path, "/dev/null"], ["qpdf", "--check", path]):
        r = run(args)
        if args[0] == "qpdf" and r.returncode:
            out.add(f"qpdf --check {r.returncode}")
        for line in r.stderr.decode("utf-8", "replace").splitlines():
            if not line.startswith(("warning: ICC support", "qpdf: operation")):
                out.add(args[0] + ": " + re.sub(r"[\d.]+", "#", line.replace(str(path), "FILE"))[:90])
    return out


class Source(Pdf):
    """A document with everything the results are compared with."""

    def __init__(self, path, work):
        super().__init__(path)
        self.work = work
        self.size = self.path.stat().st_size
        self.look = Look(path)
        self.boxes = boxes(path)
        self.seen = json.loads(text_of(["mutool", "run", work / "look.js", path]))
        self.dests = destinations(path)
        self.complaints = complaints(path)
        self.entries = mutool_outline(path)
        self.info = facts(path)
        self.links = [[self.target(self.v(a)) for a in page if self.v(a).get("/Subtype") == "/Link"] for page in self.annots]
        self.views = [[self.view_of(a, i) for a in page] for i, page in enumerate(self.annots)]
        self.uses = [self.drawn(i) for i in range(len(self.pages))]
        self.dangling = dangling(self)
        self.files = attachments(path, work)
        ids = re.findall(r"^\s*(\d+)\s+\d+ \w+ .*?\s(\d+)\s+(\d+)\s+[\d.]+\s+[\d.]+\s+\S+\s+\S+%?$", text_of(["pdfimages", "-list", path]), re.M)
        self.images = collections.defaultdict(set)
        for page, number, generation in ids:
            self.images[int(page) - 1].add(f"{number} {generation} R")
        caps = json.loads(run(["qpdf", "--json=2", "--json-key=encrypt", path]).stdout)["encrypt"]
        can = caps["capabilities"]
        self.restricted = caps["encrypted"] and not caps["ownerpasswordmatched"] and not all(can.values())
        self.can_change = not self.restricted or can["modifyassembly"] or can["modifyother"]
        self.can_crop = not self.restricted or can["modifyother"]
        self.can_copy = not self.restricted or (self.can_change and can["extract"])
        self.signed = any(self.v(f["values"].get("/FT")) == "/Sig" and self.v(f["values"].get("/V")) for f in self.fields) or \
            any(k in (self.get(self.root, "/Perms") or {}) for k in ("/DocMDP", "/UR3", "/UR"))

    @functools.cached_property
    def plain_copy(self):
        """Without object streams: qpdf ignores updates of some objects inside them."""
        out = self.work / f"plain {self.path.name}"
        run(["qpdf", "--object-streams=disable", self.path, out])
        return Pdf(out)

    def control(self, changes):
        """A copy in which qpdf changed only the rotation and crop of pages. changes: {page: (turn, crop)}"""
        objects = {}
        for page, (turn, crop) in changes.items():
            d = dict(self.plain_copy.pages[page])
            d["/Rotate"] = ((self.v(d.get("/Rotate")) or 0) + turn) % 360
            if crop == "all":
                d.pop("/CropBox", None)
            elif crop:
                d["/CropBox"] = self.cut_box(page, crop)
            objects["obj:" + self.plain_copy.refs[page]] = {"value": d}
        update, out = self.work / "control.json", self.work / "control.pdf"
        update.write_text(json.dumps({"version": 2, "parameters": {"decodelevel": "none"}, "qpdf": [{"jsonversion": 2, "pushedinheritedpageresources": False, "calledgetallpages": False, "maxobjectid": 0}, objects]}))
        r = run(["qpdf", self.plain_copy.path, f"--update-from-json={update}", out])
        assert r.returncode in (0, 3), r.stderr
        return out

    def shown(self, page):
        """The visible part of a page, and its size as displayed."""
        p = self.pages[page]
        media = [float(self.v(x)) for x in self.v(p["/MediaBox"])]
        crop = [float(self.v(x)) for x in self.v(p.get("/CropBox")) or media]
        x0, x1, y0, y1 = (f(g(b[i], b[i + 2]) for b in (media, crop)) for i, f, g in ((0, max, min), (0, min, max), (1, max, min), (1, min, max)))
        turned = (self.v(p.get("/Rotate")) or 0) % 180 != 0
        return (x0, y0, x1, y1), ((y1 - y0, x1 - x0) if turned else (x1 - x0, y1 - y0))

    def cut_box(self, page, crop):
        (x0, y0, x1, y1), _ = self.shown(page)
        corners = []
        for u, v in (crop[:2], crop[2:]):
            for _ in range((self.v(self.pages[page].get("/Rotate")) or 0) % 360 // 90):
                u, v = v, 1 - u  # one quarter turn back
            corners.append((x0 + u * (x1 - x0), y1 - v * (y1 - y0)))
        (a, b), (c, d) = corners
        return [round(x, 4) for x in (min(a, c), min(b, d), max(a, c), max(b, d))]

    @functools.cached_property
    def weights(self):
        found = collections.Counter(page for page, *_ in self.tags[1])
        return [(found[i] + 1) / (sum(found.values()) + len(self.pages)) for i in range(len(self.pages))]

    @functools.cached_property
    def tree_text(self):
        return tree_text(self.path)

    @functools.cached_property
    def everything(self):
        return [Item(0, p) for p in range(len(self.pages))]

    @functools.cached_property
    def strays(self):
        """Elements that the list for pages or that of IDs names, but that aren't in the tree."""
        live = {e["ref"] for e in self.tags[0]}
        named = [e for w in Check.numbers(self).values() for e in (w if isinstance(w, list) else [w])]
        named += [e for _, e in self.tree(self.get(self.root, "/StructTreeRoot", "/IDTree"), "/Names")]
        return {e for e in named if self.v(e) is not None} - live

    @functools.cached_property
    def owned(self):
        """Every text with the pages it belongs to. True: it mustn't stay if even one of them goes."""
        out = []
        for i, page in enumerate(self.annots):
            for a in page:
                out += [("annotation", {i}, False, s) for s in self.strings(a)]
            out += [("page text", {i}, False, line) for line in self.look.text["poppler"][i].splitlines() if len(bare(line)) >= 12]
        where = {a: i for i, page in enumerate(self.annots) for a in page}
        for f in self.fields:
            pages = {where[w] for w in f["widgets"] if w in where}
            out += [("field", pages, False, s) for k in f["values"].values() for s in self.strings(k)]
            out.append(("field", pages, False, f["name"].split(".")[-1]))
        out += [("outline", e["pages"], False, e["title"]) for e in self.outline if e["title"]]
        for e in self.tags[0]:
            out += [("tag", e["pages"] - {None}, k in ("/ActualText", "/Alt", "/E"), s) for k, s in e["text"].items()]
        out += [("layer", self.layer_pages[g], False, name) for g, name, _ in self.layers if name]
        for name, d in self.named.items():
            out.append(("destination", {self.place(d)[0]} if self.place(d) else set(), False, name))
        return out


def tree_text(path):
    """What poppler reads by way of the tags. It lists attributes in the order of the file, which means nothing."""
    text = re.sub(r"Object \d+ \d+", "Object", text_of(["pdfinfo", "-struct-text", path]))
    return digest(re.sub(r"(?:^ +/.*\n)+", lambda m: "".join(sorted(m[0].splitlines(True))), text, flags=re.M).encode())


def dangling(pdf):
    out = collections.Counter()

    def walk(x, path):
        if isinstance(x, dict):
            for k, w in x.items():
                walk(w, path + k if k.isascii() else path)
        elif isinstance(x, list):
            for w in x:
                walk(w, path)
        elif isinstance(x, str) and REF.fullmatch(x) and pdf.o.get(x) is None:
            out[path] += 1

    for x in [pdf.trailer, *pdf.o.values()]:
        walk(x, "")
    return out


def facts(path):
    lines = text_of(["pdfinfo", path]).splitlines()
    keep = ("Title:", "Subject:", "Keywords:", "Author:", "Creator:", "Producer:", "CreationDate:", "Encrypted:", "Form:", "JavaScript:", "Tagged:")
    return {line.split(":")[0]: line for line in lines if line.startswith(keep)}, run(["pdfinfo", "-meta", path]).stdout


def attachments(path, work):
    folder = work / "attached"
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir()
    run(["pdfdetach", "-saveall", path, "-o", folder])
    out = sorted((p.name, digest(p.read_bytes())) for p in folder.iterdir())
    shutil.rmtree(folder)
    return out


# ---- Comparing ----------------------------------------------------------------

Item = collections.namedtuple("Item", "source page turn crop", defaults=(0, None))  # source -1: blank, page: its size


def spec(items):
    out = []
    for i in items:
        t = f"blank:{i.page[0]}x{i.page[1]}" if i.source < 0 else f"{i.source}:{i.page}"
        t += f"@{i.turn}" if i.turn else ""
        out.append(t + ("" if not i.crop else "#all" if i.crop == "all" else "#" + "/".join(repr(c) for c in i.crop)))
    return ",".join(out)


def averaged(p):
    p = p.astype(np.float32).mean(axis=2)
    for axis in (0, 1, 0, 1, 0, 1):
        p = (np.roll(p, 1, axis) + p + np.roll(p, -1, axis)) / 3
    return p[4:-4, 4:-4]


def alike(a, b):
    """Mean and share of clearly different pixels, after averaging; None if the sizes differ by more than rounding."""
    if abs(a.shape[0] - b.shape[0]) > 1 or abs(a.shape[1] - b.shape[1]) > 1:
        return None
    h, w = min(a.shape[0], b.shape[0]), min(a.shape[1], b.shape[1])
    d = np.abs(averaged(a[:h, :w]) - averaged(b[:h, :w]))
    return float(d.mean()), float((d > 64).mean())


class Check:
    def __init__(self, out, sources, items, extract, count, work):
        self.r, self.sources, self.items, self.extract, self.count, self.work = Pdf(out), sources, items, extract, count, work
        self.problems = []
        self.first = {}
        for i, item in enumerate(items):
            self.first.setdefault((item.source, item.page), i)
        self.places = collections.defaultdict(set)
        for i, item in enumerate(items):
            self.places[item.source, item.page].add(i)
        self.kept = [{i.page for i in items if i.source == n} for n in range(len(sources))]
        self.used = [n for n, k in enumerate(self.kept) if k or n == 0]
        self.drops = [len(k) < len(s.pages) for k, s in zip(self.kept, sources)]

    def bad(self, what, detail=""):
        self.problems.append(f"{what}: {detail}"[:400] if detail != "" else what)

    def same(self, what, got, want):
        if got != want:
            self.bad(what, f"got {str(got)[:150]}, expected {str(want)[:150]}")

    def all(self):
        self.same("number of pages", len(self.r.pages), len(self.items))
        if len(self.r.pages) != len(self.items):
            return
        for part in (self.looks, self.links, self.outline, self.labels, self.fields, self.tags, self.document, self.structure, self.leaks):
            part()

    def looks(self):
        look, controls, made = Look(self.r.path), {}, boxes(self.r.path)
        for n, s in enumerate(self.sources):
            changes = {i.page: (i.turn, i.crop) for i in self.items if i.source == n and (i.turn or i.crop)}
            for i in self.items:  # the control holds each page only once
                assert i.source != n or i.page not in changes or changes[i.page] == (i.turn, i.crop)
            if changes:
                path = s.control(changes)
                controls[n] = Look(path), {t: (pictures(path, t), pictures(s.path, t), pictures(self.r.path, t)) for t in look.hashes}
        for at, i in enumerate(self.items):
            where = f"page {at} ({i.source}:{i.page})"
            if i.source < 0:
                w, h = i.page
                for tool in look.hashes:
                    p = pictures(self.r.path, tool)[at]
                    if p.shape != (h, w, 3) or p.min() < 255:
                        self.bad(f"{tool} picture of a blank page", where)
                    self.count[tool + " pictures"] += 1
                    self.same(f"{tool} text of a blank page", look.text[tool][at].strip(), "")
                continue
            s = self.sources[i.source]
            changed = bool(i.turn or i.crop)
            want = controls[i.source][0] if changed else s.look
            for tool in look.hashes:
                self.count[tool + " pictures"] += 1
                self.count[tool + " texts"] += 1
                if look.hashes[tool][at] != want.hashes[tool][i.page]:
                    # MuPDF blends a page in another way if its resources merely list something transparent, and
                    # qpdf drops what isn't used as well. So its copy has to look exactly the same then.
                    if look.hashes[tool][at] == self.extracted_by_qpdf(want.path, i.page, tool):
                        self.count[f"{tool} pictures that match only qpdf's extract"] += 1
                    elif not changed and look.hashes[tool][at] == self.joined_by_qpdf(tool, at):
                        # The first document's output intent sets the colours of all pages in poppler.
                        self.count[f"{tool} pictures that match only qpdf's join"] += 1
                    else:
                        self.bad(f"{tool} picture differs", where)
                if look.text[tool][at] != want.text[tool][i.page]:
                    self.bad(f"{tool} text differs", where)
                if changed:
                    _, before, after = controls[i.source][1][tool]
                    self.turned(tool, where, s, i, before[i.page], after[at])
            (box, _), rotation = s.shown(i.page), (s.boxes[i.page]["rot"][0] + i.turn) % 360
            self.same(f"rotation of {where}", made[at]["rot"][0], rotation)
            self.same(f"media box of {where}", made[at]["MediaBox"], s.boxes[i.page]["MediaBox"])
            if i.crop != "all":
                box = s.cut_box(i.page, i.crop) if i.crop else s.boxes[i.page]["CropBox"]
                if max(abs(a - b) for a, b in zip(made[at]["CropBox"], box)) > 0.011:  # pdfinfo prints two digits
                    self.bad(f"crop box of {where}", f"{made[at]['CropBox']} {box}")

    def joined_by_qpdf(self, tool, at):
        if not hasattr(self, "joined"):
            out, args = self.work / "joined.pdf", []
            for i in self.items:
                args += [self.sources[i.source].path, i.page + 1] if i.source >= 0 else []
            run(["qpdf", self.sources[0].path, "--pages", *args, "--", out])
            self.joined = Look(out).hashes
        return self.joined[tool][at - sum(i.source < 0 for i in self.items[:at])]

    def extracted_by_qpdf(self, path, page, tool):
        out = self.work / "one.pdf"
        run(["qpdf", "--remove-unreferenced-resources=yes", path, "--pages", ".", page + 1, "--", out])
        return Look(out).hashes[tool][0]

    def turned(self, tool, where, s, i, before, after):
        """By eye, so to speak: the picture of the source, cut and turned here, looks like the result."""
        if i.crop == "all":
            return
        if i.crop:
            w, h = s.shown(i.page)[1]
            l, t, r, b = (round(c * size) for c, size in zip(i.crop, (w, h, w, h)))
            before = before[t:b, l:r]
        d = [alike(np.rot90(before, -q), after) for q in range(4)]
        q = i.turn % 360 // 90
        self.count[tool + " pictures turned or cut here"] += 1
        if d[q] is None or d[q][0] > 12 or d[q][1] > 0.02:
            self.bad(f"{tool} picture isn't the source's, cut and turned", f"{where} {d}")
        elif any(x is not None and x[0] < d[q][0] for x in d):
            self.bad(f"{tool} picture is turned the wrong way", f"{where} {d}")
        self.count["worst mean difference"] = max(self.count["worst mean difference"], d[q][0] if d[q] else 0)
        self.count["worst share of different pixels"] = max(self.count["worst share of different pixels"], d[q][1] if d[q] else 0)

    def moved(self, n, to):
        """Where something that led to a page of a source should lead now."""
        if to is None or to[0] == "action":
            return to
        return (self.first[n, to[0]], to[1]) if (n, to[0]) in self.first else None

    def links(self):
        r = self.r
        seen = json.loads(text_of(["mutool", "run", self.work / "look.js", r.path]))
        for at, i in enumerate(self.items):
            if i.source < 0:
                self.same(f"annotations of blank page {at}", len(r.annots[at]), 0)
                continue
            s, where = self.sources[i.source], f"page {at} ({i.source}:{i.page})"
            got = [r.target(r.v(a)) for a in r.annots[at] if r.v(a).get("/Subtype") == "/Link"]
            want = [self.moved(i.source, t) for t in s.links[i.page]]
            self.count["links"] += len(want)
            self.count["links to pages"] += sum(t is not None and t[0] != "action" for t in want)
            self.count["links cut"] += sum(a is not None and b is None for a, b in zip(s.links[i.page], want))
            if got != want:
                wrong = [(k, a, b) for k, (a, b) in enumerate(zip(got, want)) if a != b]
                self.bad("links", f"{where}: {len(got)} for {len(want)}, {wrong[:2]}")
            views = [r.view_of(a, at) for a in r.annots[at]]
            self.count["annotations"] += len(views)
            if len(views) != len(s.views[i.page]):
                self.bad("number of annotations", where)
            for k, (a, b) in enumerate(zip(views, s.views[i.page])):
                if a != b:
                    self.bad("annotation", f"{where} number {k}: {[(x, y) for x, y in zip(json.loads(a).items(), json.loads(b).items()) if x != y][:2]}")
            for a in r.annots[at]:
                if r.v(a).get("/P") is not None and r.v(a)["/P"] != r.refs[at]:
                    self.bad("annotation names another page", where)
            # The same as MuPDF sees it. It leaves links that lead nowhere out.
            old, new = s.seen[i.page], seen[at]
            want = [[b, t if isinstance(t, str) else self.first.get((i.source, t))] for b, t in old["links"]]
            want = [x for x in want if x[1] is not None]
            new = [x for x in new["links"] if x[1] != -1]
            self.count["links seen by mutool"] += len(want)
            if [t for _, t in new] != [t for _, t in want]:
                self.bad("links seen by mutool", f"{where}: {len(new)} for {len(want)}")
            elif not i.turn and not i.crop and rounded(new) != rounded(want):
                self.bad("places of links seen by mutool", where)
            self.count["fields seen by mutool"] += len(old["fields"])
            self.same(f"fields seen by mutool on {where}", seen[at]["fields"], old["fields"])
        self.seen = seen
        opens = r.root.get("/OpenAction")
        s = self.sources[0]
        before = s.root.get("/OpenAction")
        to = [x and (x.place(o) if isinstance(x.v(o), list) else x.target({"/A": o})) for x, o in ((r, opens), (s, before))]
        self.same("page shown first", to[0], self.moved(0, to[1]))
        # Named destinations, as poppler sees them.
        want = collections.Counter((self.first[n, p], rest) for n in self.used for p, rest, _ in self.sources[n].dests if (n, p) in self.first)
        got = collections.Counter((p, rest) for p, rest, _ in destinations(r.path))
        self.count["named destinations seen by poppler"] += sum(want.values())
        if got != want:
            self.bad("named destinations", f"extra {list((got - want).items())[:3]} missing {list((want - got).items())[:3]}")
        names = {name for p, _, name in self.sources[0].dests if (0, p) in self.first}
        if missing := names - {name for _, _, name in destinations(r.path)}:
            self.bad("names of destinations changed", str(list(missing)[:3]))

    def outline(self):
        r, wanted = self.r, []
        for n in self.used:
            kept = self.kept[n]
            for e in self.sources[n].outline:
                # An entry with no page of its own or below may stay, except in an extract, where only web links do.
                neutral = not e["pages"]
                if e["pages"] & kept:
                    need = True
                elif neutral and e["below"][0] == e["below"][1]:
                    need = not self.extract or (e["to"] is not None and "/URI" in str(e["to"][1].get("/S")))
                else:
                    need = neutral and not self.extract
                if need:
                    wanted.append((n, (e["depth"], e["title"], self.moved(n, e["to"]))))
        got = [(e["depth"], e["title"], e["to"]) for e in r.outline]
        self.count["outline entries"] += len(wanted)
        mine = collections.Counter(json.dumps(x) for x in got)
        theirs = collections.Counter(json.dumps(x) for _, x in wanted)
        if mine != theirs:
            self.bad("outline", f"extra {list(mine - theirs)[:2]} missing {list(theirs - mine)[:2]}")
        for n in self.used:
            order = [x for m, x in wanted if m == n and x[2] and x[2][0] != "action"]
            of = [x for x in got if x[2] and x[2][0] != "action" and self.items[x[2][0]].source == n]
            if order != of:
                self.bad("order of the outline", f"source {n}")
        if all(e["sound"] for n in self.used for e in self.sources[n].outline) and not all(e["sound"] for e in r.outline):
            self.bad("outline is linked badly", str([e["title"] for e in r.outline if not e["sound"]][:3]))
        got = [t for t, _ in mutool_outline(r.path)]
        self.same("outline seen by mutool", collections.Counter(got), collections.Counter(self.as_mutool(t) for _, (_, t, _) in wanted))

    def as_mutool(self, title):
        if not hasattr(Check, "titles"):
            Check.titles = {}
        for s in self.sources:
            if s.path not in Check.titles:
                Check.titles[s.path] = {e["title"]: t for e, (t, _) in zip(s.outline, s.entries)}
            if title in Check.titles[s.path]:
                return Check.titles[s.path][title]
        return title

    def labels(self):
        r = self.r
        if not any(self.sources[n].labels for n in self.used if self.kept[n]):
            return self.same("page labels", r.labels, None)
        want = []
        for at, i in enumerate(self.items):
            labels = self.sources[i.source].labels if i.source >= 0 else None
            want.append("" if i.source < 0 else labels[i.page] if labels else str(at + 1))
        self.count["page labels"] += len(want)
        self.same("page labels", r.labels, want)
        self.same("page labels seen by mutool", [p["label"] for p in self.seen], want)

    def fields(self):
        r, names = self.r, collections.Counter(f["name"] for f in self.r.fields)
        doubled = {n for n, c in names.items() if c > 1}
        if doubled and not any(c > 1 for n in self.used for c in collections.Counter(f["name"] for f in self.sources[n].fields).values()):
            self.bad("two fields with one name", str(list(doubled)[:3]))
        shown = {a for page in r.annots for a in page}
        roots = {}
        for at, i in enumerate(self.items):
            if i.source < 0:
                continue
            s, where = self.sources[i.source], f"page {at} ({i.source}:{i.page})"
            for a, b in zip(r.annots[at], s.annots[i.page]):
                old, new = s.field_by_widget.get(b), r.field_by_widget.get(a)
                if s.v(b).get("/Subtype") != "/Widget" or old is None:
                    continue
                self.count["fields on pages"] += 1
                if new is None:
                    self.bad("widget can't be reached from the form", f"{where} {old['name']}")
                    continue
                if s.value_of(old) != r.value_of(new):
                    self.bad("field changed", f"{where} {old['name']}: {r.value_of(new)[:160]} was {s.value_of(old)[:160]}")
                if old["sound"] and not new["sound"]:
                    self.bad("field has a wrong parent", f"{where} {new['name']}")
                head, _, rest = old["name"].partition(".")
                now, _, others = new["name"].partition(".")
                if rest != others or not re.fullmatch(re.escape(head) + r"( \d+)?", now):
                    self.bad("field got a strange name", f"{old['name']} -> {new['name']}")
                if i.source == 0 and at == self.first[0, i.page] and new["name"] != old["name"]:
                    self.bad("field of the first document renamed", f"{old['name']} -> {new['name']}")
                # Widgets of one field stay together, those of different documents or copies don't.
                group = (i.source, old["ref"], at if at != self.first[i.source, i.page] else -1)
                if roots.setdefault(new["ref"], group) != group:
                    self.bad("fields were joined", f"{where} {new['name']}")
        for f in r.fields:
            if f["widgets"] and not set(f["widgets"]) <= shown and all(
                    w in {a for p in self.sources[n].annots for a in p} for n in self.used for g in self.sources[n].fields for w in g["widgets"]):
                self.bad("field without a place on a page", f["name"])
        form, ends = r.get(r.root, "/AcroForm") or {}, {f["ref"] for f in r.fields}
        order = r.listed(form.get("/CO"))
        if any(f not in ends for f in order) and not any(
                set(s.listed((s.get(s.root, "/AcroForm") or {}).get("/CO"))) - {f["ref"] for f in s.fields} for s in self.sources):
            self.bad("order of calculation names unknown fields")

    def tags(self):
        r, (elements, marks, notes) = self.r, self.r.tags
        sound = all(e["sound"] for n in self.used for e in self.sources[n].tags[0])
        if sound and not all(e["sound"] for e in elements):
            self.bad("tag names another parent", str([e["path"] for e in elements if not e["sound"]][:2]))
        by_page, source_marks = collections.defaultdict(dict), collections.defaultdict(dict)
        for key, rows in marks.items():
            by_page[key[0]][key[1:]] = rows
        for n in self.used:
            for key, rows in self.sources[n].tags[1].items():
                source_marks[n, key[0]][key[1:]] = rows
        parents = {r.v(k): w for k, w in r.tree(r.get(r.root, "/StructTreeRoot", "/ParentTree"), "/Nums")}
        live = {e["ref"] for e in elements}
        # Some documents name such elements themselves. They may stay only if all pages do.
        strays = any(self.sources[n].strays and not self.drops[n] for n in self.used)
        for n, w in parents.items():
            for e in r.v(w) if isinstance(r.v(w), list) else [w]:
                if r.v(e) is None:
                    self.count["empty places in parent trees"] += 1
                elif e not in live and not strays:
                    self.bad("parent tree names an element that isn't in the tree", str(n))
        for _, e in r.tree(r.get(r.root, "/StructTreeRoot", "/IDTree"), "/Names"):
            if e not in live and not strays:
                self.bad("list of IDs names an element that isn't in the tree")
        numbers = collections.Counter(d[k] for d in r.o.values() if isinstance(d, dict) for k in ("/StructParents", "/StructParent") if isinstance(d.get(k), int))
        before = [collections.Counter(d[k] for d in self.sources[n].o.values() if isinstance(d, dict) for k in ("/StructParents", "/StructParent")
                                      if isinstance(d.get(k), int)) for n in self.used]
        if max(numbers.values(), default=0) > 1 and all(max(c.values(), default=0) <= 1 for c in before):
            self.bad("two pages or annotations with one number for tags", str(numbers.most_common(2)))
        whole = all(not (set(self.numbers(self.sources[n])) - set(c)) for n, c in zip(self.used, before))
        if whole and set(parents) - set(numbers):
            self.bad("parent tree has numbers that nothing uses", str(sorted(set(parents) - set(numbers))[:5]))
        if r.root.get("/StructTreeRoot") is None and any(self.sources[n].tags[1] and any(k[0] in self.kept[n] for k in self.sources[n].tags[1]) for n in self.used):
            return self.bad("all tags are gone")
        for at, i in enumerate(self.items):
            if i.source < 0:
                continue
            s, where = self.sources[i.source], f"page {at} ({i.source}:{i.page})"
            old, new = source_marks[i.source, i.page], by_page[at]
            self.count["marked contents"] += len(old)
            if set(old) != set(new):
                self.bad("marked contents", f"{where}: {len(new)} for {len(old)}, e.g. {list(set(old) ^ set(new))[:3]}")
            number = r.pages[at].get("/StructParents")
            entry = r.v(parents.get(number)) if number is not None else None
            old_parents = self.numbers(s).get(s.pages[i.page].get("/StructParents"))
            for key in set(old) & set(new):
                a, b = old[key], new[key]
                if len(a) != len(b):
                    self.bad("content has another number of tags", where)
                for x, y in zip(a, b):
                    if x["path"] != y["path"]:
                        self.bad("tags", f"{where} {key}: {y['path']} was {x['path']}")
                    if x["lang"] != y["lang"] and x["lang"]:
                        self.bad("language of tags", f"{where} {key}: {y['lang']} was {x['lang']}")
                    for k in ("/ActualText", "/Alt", "/E", "/T"):
                        if x["text"].get(k) != y["text"].get(k) and not (y["text"].get(k) is None and not x["pages"] <= self.kept[i.source]):
                            self.bad("text of a tag", f"{where} {key} {k}: {y['text'].get(k)} was {x['text'].get(k)}")
                        self.count["texts of tags"] += k in x["text"]
                place = key[0]
                if len(key) == 1 and isinstance(old_parents, list) and len(old_parents) > place and old_parents[place] == a[-1]["ref"]:
                    if not isinstance(entry, list) or len(entry) <= place or entry[place] != b[-1]["ref"]:
                        self.bad("parent tree leads to another tag", f"{where} {key}")
            for a, b in zip(r.annots[at], s.annots[i.page]):
                if b in s.tags[2]:
                    self.count["tagged annotations"] += 1
                    if a not in notes or notes[a]["path"] != s.tags[2][b]["path"]:
                        self.bad("annotation lost its tag", f"{where} {s.tags[2][b]['path']}")
                    elif self.numbers(s).get(s.v(b).get("/StructParent")) is not None and parents.get(r.v(a).get("/StructParent")) != notes[a]["ref"]:
                        self.bad("annotation leads to another tag", where)
        # With all pages once, poppler should read the same through the tags.
        if elements and self.items in (self.sources[0].everything, self.sources[0].everything[::-1]) and self.used == [0]:
            self.count["whole trees read by poppler"] += 1
            if tree_text(r.path) != self.sources[0].tree_text:
                self.bad("text that poppler reads through the tags")

    @staticmethod
    def numbers(pdf):
        if not hasattr(pdf, "parents"):
            pdf.parents = {pdf.v(k): (pdf.v(w) if isinstance(pdf.v(w), list) else w) for k, w in pdf.tree(pdf.get(pdf.root, "/StructTreeRoot", "/ParentTree"), "/Nums")}
        return pdf.parents

    def document(self):
        r, s = self.r, self.sources[0]
        got, want = facts(r.path), s.info
        for k in ("Title", "Subject", "Keywords", "Author", "Creator", "Producer", "CreationDate", "Encrypted"):
            self.same("document property", got[0].get(k), want[0].get(k))
        metadata = want[1]
        if self.drops[0] and 0 not in self.kept[0]:
            # Some programs keep a picture of the first page there. It has to go with the page, and nothing else.
            metadata = re.sub(rb"<(\w+):Thumbnails.*?</\1:Thumbnails>", b"", metadata, flags=re.S)
        self.same("document metadata", digest(got[1]), digest(metadata))
        files = []
        for n in self.used:
            if not self.drops[n] or (n == 0 and not self.extract):
                files += [h for _, h in self.sources[n].files]
        self.count["attachments"] += len(files)
        got = [h for _, h in attachments(r.path, self.work)]
        # pdfdetach writes files of the same name over each other.
        self.same("attachments", set(got), set(files))
        listed = len(re.findall(r"^\d+: ", text_of(["pdfdetach", "-list", r.path]), re.M))
        self.same("number of attachments", listed, len(files))
        want = []
        for n in self.used:  # a layer goes with the last page that uses it
            on = self.sources[n].layer_pages
            want += [(name, shows) for g, name, shows in self.sources[n].layers if on[g] & self.kept[n] or not on[g]]
        self.count["layers"] += len(want)
        self.same("layers", sorted(str(x[1:]) for x in r.layers), sorted(map(str, want)))

    def structure(self):
        r, known = self.r, set().union(*(self.sources[n].complaints for n in self.used))
        if new := complaints(r.path) - known:
            self.bad("new complaints", "; ".join(sorted(new))[:300])
        in_tree = set(r.refs)
        if len(in_tree) != len(r.refs):
            self.bad("a page is in the tree twice")
        for ref, d in r.o.items():
            if isinstance(d, dict) and (d.get("/Type") == "/Page" or ("/MediaBox" in d and "/Kids" not in d and "/Contents" in d)) and ref not in in_tree:
                self.bad("a page outside the page tree", ref)
        before = sum((self.sources[n].dangling for n in self.used), collections.Counter())
        if new := {k: c for k, c in dangling(r).items() if k not in before}:
            self.bad("references to nothing", str(new))

    def leaks(self):
        if not any(self.drops[n] for n in self.used):
            return
        r, secret, known = self.r, [], []
        for n in self.used:
            s, kept = self.sources[n], self.kept[n]
            for kind, pages, strict, text in s.owned:
                gone = pages and (bool(pages - kept) if strict else not pages & kept)
                (secret if gone else known).append((kind, text))
            known += [("info", t) for t in s.strings(s.trailer.get("/Info"))] + [("text", s.look.text["poppler"][p]) for p in kept]
            # What a page that stays has in its own drawing, even if no reader finds it there, and the names of fonts.
            known += [("text", s.data[c].decode("latin-1")) for p in kept for c in s.listed(s.pages[p].get("/Contents"))]
            known += [("font", d["/BaseFont"]) for d in s.o.values() if isinstance(d, dict) and isinstance(d.get("/BaseFont"), str)]
            # Illustrator keeps a small picture of the first page in the description of the document.
            self.count["leak searches: picture in metadata"] += 0 not in kept
            if n == 0 and 0 not in kept and b"<xmpGImg:image>" in r.data.get(r.root.get("/Metadata"), b""):
                self.bad("LEAK of a picture of the first page in the metadata")
        allowed, corpus = {t for _, t in known}, "\n".join(bare(t) for _, t in known)
        found, names = [], []

        def walk(x):
            if isinstance(x, dict):
                for k, w in x.items():
                    names.append(k[1:])
                    walk(w)
            elif isinstance(x, list):
                for w in x:
                    walk(w)
            elif isinstance(x, str) and not REF.fullmatch(x):
                (names if string(x) is None else found).append(x[1:] if string(x) is None else string(x))

        for x in [r.trailer, *r.o.values()]:
            walk(x)
        exact, names, joined = set(found), set(names), "\n".join(map(bare, found))
        # Packed fonts and pictures hold no text, so only the other streams are searched.
        # Nor are packed objects, as each of them was looked at above.
        streams = [(k, d) for k, d in r.data.items() if d and r.o[k].get("/Type") not in ("/ObjStm", "/XRef") and r.o[k].get("/Subtype") != "/Image" and not {"/Length1", "/Length2", "/FunctionType"} & set(r.o[k])]
        hay = b"\n".join(re.sub(rb"<[^>]*>", b" ", d) if r.o[k].get("/Type") == "/Metadata" else d for k, d in streams)
        for kind, text in sorted(set(secret)):
            short = bare(text)
            if len(short) < 4 or text in allowed or short in corpus:
                self.count["leak searches skipped, also on a page that stays"] += 1
                continue
            self.count[f"leak searches: {kind}"] += 1
            place = "a string" if text in exact or (kind == "destination" and text in names) or (len(short) >= 8 and short in joined) else None
            if not place and len(short) >= 8 and any(text.encode(c, "ignore") in hay for c in ("utf-8", "utf-16-be") if text.encode(c, "ignore")):
                place = "a stream"
            if place:
                self.bad(f"LEAK of {kind} in {place}", repr(text[:60]))
        hashes = {r.hash[k]: k for k in r.data}
        gone, stays = {}, set()
        for n in self.used:
            s, kept = self.sources[n], self.kept[n]
            for p in range(len(s.pages)):
                mine = {k: kind for kind, keys in (("drawing", s.uses[p]), ("picture", s.images[p]), ("content", s.listed(s.pages[p].get("/Contents"))))
                        for k in keys if k in s.data and len(s.data[k]) > 20}
                if p in kept:
                    stays |= {s.hash[k] for k in mine}
                else:
                    gone.update({s.hash[k]: f"{kind} {k} of {n}:{p}" for k, kind in mine.items()})
            form = [s.hash[k] for k in self.reach(s, s.get(s.root, "/AcroForm", "/DR"))]
            stays |= set(form)
        for h, what in gone.items():
            if h not in stays:
                self.count["leak searches: " + what.split()[0]] += 1
                if h in hashes:
                    self.bad("LEAK of a stream", f"{what} is {hashes[h]}")

    @staticmethod
    def reach(s, x):
        todo, seen = [x], set()
        while todo:
            x = todo.pop()
            if isinstance(x, str) and REF.fullmatch(x):
                if x in seen:
                    continue
                seen.add(x)
                x = s.v(x)
            todo += list(x.values()) if isinstance(x, dict) else x if isinstance(x, list) else []
        return {k for k in seen if k in s.data}


# ---- What is done with each document ------------------------------------------

def operations(s, partner, second, restricted):
    """(name, sources, items, extract)"""
    n, one = len(s.pages), [s]
    everything = s.everything
    random_ = random.Random(s.path.stem)
    yield "identity", one, everything, False
    yield "reverse", one, everything[::-1], False
    yield "shuffle", one, random_.sample(everything, n), False
    if n > LONG:  # every page is turned, but each by one of the angles only
        yield "rotate", one, [i._replace(turn=90 * (i.page % 3 + 1)) for i in everything], False
    for turn in (90, 180, 270) if n <= LONG else ():
        yield f"rotate {turn}", one, [i._replace(turn=turn) for i in everything], False
    if n > 2:
        yield "delete", one, everything[:n // 3] + everything[max(2 * n // 3, n // 3 + 1):], False
    if n > 1:
        for p in sorted({0, n // 2, n - 1}):
            yield f"extract page {p}", one, [everything[p]], True
        yield "extract range", one, everything[n // 4:max(3 * n // 4, n // 4 + 1)], True
        step = max(1, -(-n // 4))
        for at in range(0, n, step):
            yield f"split {step} part {at // step}", one, everything[at:at + step], True
    yield "duplicate", one, [i for i in everything for _ in range(2 if i.page < 4 else 1)] + everything[:1], False
    w, h = (max(3, round(x)) for x in s.shown(0)[1])
    yield "blank", one, [Item(-1, (w, h)), everything[0], Item(-1, (300, 200)), *everything[1:], Item(-1, (595, 842))], False
    cropped = []
    for i in everything:
        w, h = s.shown(i.page)[1]
        l, t, r, b = round(w * .12), round(h * .2), round(w * .83), round(h * .71)
        cropped.append(i._replace(crop="all" if i.page % 5 == 4 else (l / w, t / h, r / w, b / h), turn=(0, 90, 0, 270, 0, 180)[i.page % 6]))
    yield "crop", one, cropped, False
    other = [Item(1, p) for p in range(len(partner.pages))]
    yield "merge", [s, partner], everything + other, False
    yield "merge, other first", [s, partner], other + everything, False
    yield "merge with itself", [s, s], everything + [Item(1, i.page) for i in everything], False
    some = other[len(other) // 3:len(other) // 3 + 3]
    yield "insert some pages", [s, partner], everything[:(n + 1) // 2] + some + everything[(n + 1) // 2:], False
    yield "extract from two", [s, partner], everything[n // 2:n // 2 + 2] + some[:2], True
    a, b = everything[:LONGEST_STACK], [Item(1, p) for p in range(len(second.pages))][:LONGEST_STACK][::-1]
    yield "interleave", [s, second], [x for k in range(max(len(a), len(b))) for x in (a[k:k + 1] + b[k:k + 1])], False
    for other in restricted:
        yield "merge with restricted", [s, other], everything + [Item(1, 0)], False


def rotated_controls_agree(s):
    """qpdf has a command of its own for turning pages. It has to agree with our control files."""
    out = s.work / "rotated.pdf"
    run(["qpdf", s.path, "--rotate=+90:1-z", out])
    return Look(out).hashes == Look(s.control({p: (90, None) for p in range(len(s.pages))})).hashes


def quire(tool, *args):
    r = run([tool, *args])
    try:
        return json.loads(r.stdout.decode("utf-8", "replace"), strict=False)
    except ValueError:
        return {"status": "crashed", "message": r.stderr.decode("utf-8", "replace")[-300:], "code": r.returncode}


def by_qpdf(sources, items, out):
    """The same pages taken by qpdf, for comparing sizes."""
    args = ["qpdf", "--empty", "--pages"]
    for n, s in enumerate(sources):
        if pages := [str(i.page + 1) for i in items if i.source == n]:
            args += [s.path, ",".join(pages)]
    run(args + ["--", out])
    return out.stat().st_size if out.exists() else None


@functools.lru_cache(maxsize=5)
def source(path, work):
    return Source(path, work)


def document(job):
    tool, files, index, work, restricted = job
    work = work / str(os.getpid())
    work.mkdir(exist_ok=True)
    (work / "look.js").write_text(MUTOOL_SCRIPT)
    me = source(files[index], work)
    free = [f for f in files[index + 1:] + files[:index + 1] if f not in restricted]
    partner, second = (source(free[(k - 1) % len(free)], work) for k in PARTNERS)
    blocked = [source(f, work) for f in restricted[:1]] if index % 10 == 0 else []
    rows, count = [], collections.Counter()
    if not me.restricted and not rotated_controls_agree(me):
        rows.append({"op": "control", "status": "", "problems": ["the two control files for turned pages differ"]})
    for name, sources, items, extract in operations(me, partner, second, blocked):
        out = work / "result.pdf"
        out.unlink(missing_ok=True)
        row = {"id": me.path.stem, "op": name, "with": [s.path.stem for s in sources[1:]], "pages": len(items), "problems": []}
        rows.append(row)
        args = [out, spec(items), *(s.path for s in sources), *(["--extract"] if extract else [])]
        allowed = me.can_change and (not extract or me.can_copy) and (me.can_crop or not any(i.crop for i in items)) and not any(s.restricted for s in sources[1:])
        want = "ok" if allowed else "permission"
        if any(s.signed for s in sources) and allowed:
            r = quire(tool, "pages", *args)
            if r["status"] != "needs_consent" or out.exists():
                row["problems"].append(f"a signed file gave {r['status']} without consent")
            count["refused without consent"] += 1
        r = quire(tool, "pages", *args, "--allow", "signature")
        row.update(status=r["status"], message=r["message"], warnings=r.get("warnings"))
        row["command"] = " ".join(["quire pages OUT.pdf", *(f"'{a}'" if ":" in str(a) else Path(a).name if "/" in str(a) else str(a) for a in args[1:]), "--allow signature"])
        if r["status"] != want:
            row["problems"].append(f"{want} expected, got {r['status']}: {r['message']}")
        if r["status"] != "ok":
            if out.exists():
                row["problems"].append("a refused result was left behind")
            continue
        check = Check(out, sources, items, extract, count, work)
        try:
            check.all()
        except Exception as e:  # don't let one odd file end the run
            where = e.__traceback__
            while where.tb_next:
                where = where.tb_next
            check.bad("the check itself failed", f"{e!r} in line {where.tb_lineno}")
        row["size"], row["qpdf"] = out.stat().st_size, by_qpdf(sources, items, work / "by_qpdf.pdf")
        row["sources"] = sum(s.size for s in {id(s): s for s in sources}.values())
        row["all sources"] = sum(s.size for s in sources)
        run(["qpdf", out, work / "packed.pdf"])  # tells loose packing from things that needn't be there
        row["packed"] = (work / "packed.pdf").stat().st_size
        plain_size = lambda s: by_qpdf([s], s.everything, work / "by_qpdf.pdf")
        # qpdf leaves out tags, forms, outlines and names. Each page may bring its share of them, by its tagged content.
        extras = sum(max(0, s.size - plain_size(s)) * sum(s.weights[i.page] for i in items if i.source == n) for n, s in enumerate(sources))
        # So does it with the colour profile and the description of the document, and it is fine to keep those.
        keeps = [me.data[k] for k in Check.reach(sources[0], sources[0].root.get("/OutputIntents"))] if sources[0] is me else []
        keeps = sum(len(zlib.compress(k)) for k in keeps) + len(sources[0].data.get(sources[0].root.get("/Metadata"), b""))
        row["fair"] = int((row["qpdf"] + extras + keeps) * 1.15) + 4096
        again = len({(i.source, i.page) for i in items if i.source >= 0}) < sum(i.source >= 0 for i in items)
        for key in ("size", "packed"):
            sizes = f"{row['size']}, {row['packed']} when packed by qpdf, {row['qpdf']} if made by qpdf, sources {row['all sources']}"
            if (again or any(check.drops[n] for n in check.used)) and row[key] > row["fair"]:
                check.bad(f"{key.upper()} larger than by qpdf", sizes)
            if not again and row[key] > row["all sources"] * 1.05 + 4096 + 400 * len(items):
                check.bad(f"{key.upper()} larger than the sources", sizes)
        seen = collections.Counter()
        for p in check.problems:  # a few of each kind are enough
            seen[p.split(":")[0]] += 1
            if seen[p.split(":")[0]] <= 3:
                row["problems"].append(p)
        row["kinds"] = dict(seen)
        if check.problems and (keep := os.environ.get("KEEP")):
            shutil.copy(out, Path(keep) / f"{me.path.stem} {name}.pdf".replace(" ", "_").replace(",", ""))
    left = [x.name for x in work.iterdir() if x.name.startswith((".quire", "result.pdf."))]
    if left:
        rows.append({"op": "files left behind", "status": "", "problems": left})
    return me.path.stem, rows, count


def main():
    tool, corpus, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    sys.setrecursionlimit(20000)
    files = sorted(corpus.glob("*.pdf"))
    before = {f: digest(f.read_bytes()) for f in files}
    restricted = [f for f in files if "Encrypted:       yes" in text_of(["pdfinfo", f])]
    chosen = [i for i, f in enumerate(files) if len(sys.argv) < 5 or f.stem in sys.argv[4:]]
    results, total = [], collections.Counter()
    with multiprocessing.Pool(JOBS, maxtasksperchild=8) as pool:
        for name, rows, count in pool.imap(document, [(tool, files, i, work, restricted) for i in chosen]):
            results += rows
            worst = {k: max(total[k], count[k]) for k in count if k.startswith("worst")}
            total.update({k: c for k, c in count.items() if k not in worst})
            total.update({k: c - total[k] for k, c in worst.items()})
            bad = [r for r in rows if r["problems"]]
            print("FAIL" if bad else "ok  ", name, collections.Counter(r["status"] for r in rows).most_common(), flush=True)
            for r in bad:
                for p in r["problems"]:
                    print(f"     {r['op']} {r.get('with') or ''}: {p}", flush=True)
    (work / "results.json").write_text(json.dumps({"results": results, "counts": total}, indent=1, ensure_ascii=False))
    changed = [f.name for f in files if digest(f.read_bytes()) != before[f]]
    print(f"{len(chosen)} documents, {len(results)} operations, {sum(bool(r['problems']) for r in results)} with problems")
    print("status:", dict(collections.Counter(r["status"] for r in results)))
    for k in sorted(total):
        print(f"{k}: {round(total[k], 4)}")
    parts = [r for r in results if r.get("size")]
    for title, rows, key in (("extracted and split", [r for r in parts if r["op"].startswith(("extract", "split"))], "qpdf"),
                             ("merged", [r for r in parts if r["op"].startswith("merge")], "all sources")):
        if rows:
            print(f"{title}: {sum(r['size'] for r in rows)} bytes, {key}: {sum(r[key] for r in rows)}")
    print("sources changed:", changed or "none")
    return 1 if changed or any(r["problems"] for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
