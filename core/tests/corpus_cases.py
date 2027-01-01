"""Chooses the pages, lines and new texts to try."""
import json
import re
from collections import Counter, defaultdict

from corpus_pdf import Document, View, key, norm, run, spaced


def sample_pages(n, has_lines):
    """First, second, middle and last page, or the nearest with something to edit."""
    out = []
    for p in sorted({p for p in (0, 1, n // 2, n - 1) if 0 <= p < n}):
        nearest = sorted(range(n), key=lambda q: (abs(q - p), q))
        found = next((q for q in nearest if q not in out and has_lines(q)), None)
        if found is not None:
            out.append(found)
    return sorted(out)


def choose_lines(lines, rng, count):
    """A spread over forms, slanted text, fonts and sizes."""
    groups = defaultdict(list)
    for l in lines:
        if l["editable"] and norm(l["text"]):
            short = len(norm(l["text"])) < 4
            groups[(not l["in_form"], abs(l["angle"]) < 1, short, l["font"], round(l["size"]))].append(l)
    keys = sorted(groups, key=lambda k: (k[:3], rng.random()))
    for k in keys:
        rng.shuffle(groups[k])
    out = []
    while len(out) < count and any(groups[k] for k in keys):
        for k in keys:
            if groups[k] and len(out) < count:
                out.append(groups[k].pop())
    return out


def mark_forms(path, pages, all_lines, programs, work):
    """Sets in_form on lines whose letters vanish when every form XObject is emptied."""
    objects = programs.objects.objects
    update = {}
    for k, o in objects.items():
        stream = o.get("stream")
        if stream and stream.get("dict", {}).get("/Subtype") == "/Form":
            kept = {a: b for a, b in stream["dict"].items() if a not in ("/Filter", "/DecodeParms", "/Length")}
            update[k] = {"stream": {"dict": kept, "data": ""}}
    if not update:
        return
    head = {"jsonversion": 2, "pdfversion": "1.7", "pushedinheritedpageresources": False, "calledgetallpages": False,
            "maxobjectid": max(int(k.split()[0][4:]) for k in objects if k.startswith("obj:"))}
    (work / "forms.json").write_text(json.dumps({"version": 2, "qpdf": [head, update]}))
    out = work / "noforms.pdf"
    run(["qpdf", path, f"--update-from-json={work / 'forms.json'}", str(out)])
    if not out.exists():
        return
    full, bare = Document(path), Document(out)
    for p in pages:
        rest = Counter((t.c, round(t.x, 1), round(t.y, 1)) for t in bare.stext(p))
        gone = [t for t in full.stext(p) if not t.c.isspace() and not rest[(t.c, round(t.x, 1), round(t.y, 1))]]
        view = View(full.info()[p])
        for l in all_lines[p]:
            x0, y0, x1, y1 = view.rect(l["bounds"])
            l["in_form"] = any(x0 - 1 <= t.x <= x1 + 1 and y0 - 1 <= t.y <= y1 + 1 for t in gone)


def style_cases(line, rng):
    """Another size, another colour, and both, with and without another text."""
    size, text = line["size"], line["text"]
    color = rng.choice([c for c in ("C00000", "1A80E6", "0A7A3C", "7A2BB8") if c != line["color"][:6]])
    words = text.split(" ")
    swapped = " ".join([words[-1], *words[1:-1], words[0]]) if len(words) > 1 else text + text[:1]
    return [dict(kind=kind, new=new, fonts=[], match=-1, anchor=None, scale=scale, color=c)
            for kind, new, scale, c in (("bigger", text, rng.choice([1.05, 1.12, 1.3]), None), ("smaller", text, rng.choice([0.5, 0.75, 0.93]), None),
                                        ("color", text, 1, color), ("size_color", text, rng.choice([0.8, 1.07]), color),
                                        ("size_color_text", swapped, rng.choice([0.85, 1.03]), color)) if scale == 1 or size * scale >= 1]


class Pools:
    """The words and letters a document already uses in each font."""

    def __init__(self, doc, all_lines, programs):
        self.doc, self.programs, self.lines = doc, programs, all_lines
        self.words = defaultdict(set)
        for lines in all_lines.values():
            for l in lines:
                if l["editable"]:
                    self.words[l["font"]].update(l["text"].split())
        self._used = None

    def used(self, font):
        if self._used is None:
            self._used = defaultdict(set)
            for p in range(len(self.lines)):
                for t in self.doc.stext(p):
                    self._used[key(t.font)].update(t.c)
                if len(self.lines) > 8:
                    self.doc.cache.pop(("stext", p), None)
        out = set(self._used.get(key(font), ()))
        for lines in self.lines.values():
            for l in lines:
                if l["font"] == font:
                    out |= set(l["text"])
        return out


def make_cases(line, pools, rng, fonts):
    """Dicts of kind, new text, fonts to offer, match id and anchor for one editable line."""
    text = line["text"]
    used = pools.used(line["font"])
    words = text.split()
    pool = sorted(w for w in pools.words[line["font"]] if set(w) <= used and 2 <= len(w) <= 14)
    letters = sorted(c for c in used if c.isalpha() and c.isascii()) or sorted(c for c in used if c.isalnum()) or ["a"]
    rng.shuffle(pool)

    def other(target):
        for w in pool:
            if w != target and abs(len(w) - len(target)) <= 3 and w.strip(".,;:") != target.strip(".,;:"):
                return w
        made = "".join(rng.choice(letters) for _ in range(max(2, min(8, len(target)))))
        return made if made != target else made[::-1] + letters[0]

    spots = list(re.finditer(r"\S+", text))
    if not spots:
        return []
    good = [m for m in spots if len(m.group()) >= 2 and any(c.isalpha() for c in m.group())] or spots
    target = good[len(good) // 2]
    out = []

    def add(kind, new, offered=(), match=-1, anchor=None):
        if spaced(new) != spaced(text):
            out.append({"kind": kind, "new": new, "fonts": list(offered), "match": match, "anchor": anchor})

    def swap(word):
        return text[:target.start()] + word + text[target.end():]

    add("replace", swap(other(target.group())))
    cut = rng.choice(spots)
    add("insert", text[:cut.end()] + " " + other("abcd") + text[cut.end():])
    if len(words) >= 2:
        gone = rng.randrange(len(words))
        add("delete", " ".join(w for i, w in enumerate(words) if i != gone))
    digits = [i for i, c in enumerate(text) if c.isdigit() and c.isascii()]
    if digits:
        i = rng.choice(digits)
        have = [d for d in "0123456789" if d in used and d != text[i]] or [d for d in "0123456789" if d != text[i]]
        add("digit", text[:i] + rng.choice(have) + text[i + 1:])
    add("append", text + " " + other("abcde"))
    add("prepend", other("abc") + " " + text)
    add("ligature", swap("fiffle"))
    accented = swap("né€ßñ")
    add("accented", accented)

    program = pools.programs.get(line["font"])
    drawable = program["letters"] if program else set()
    absent = [c for c in "QXZJKqzjxkWVYwvy7493&@%#" if c not in used and c not in drawable]
    if len(absent) < 2:
        absent += [c for c in "ŵőΩЖþÐøæ" if c not in used and c not in drawable]
    rng.shuffle(absent)
    exact, near, fall = fonts.exact(line["font"]), fonts.near(line["font"]), fonts.fallback(line["font"])
    unused = sorted(c for c in drawable - used if c.isalnum())
    if unused:
        rng.shuffle(unused)
        add("unused_glyph", swap("".join(unused[:3]) + letters[0]))
    if absent:
        new = swap(absent[0] + letters[len(letters) // 2] + "".join(absent[1:3]) + letters[0])
        add("absent", new)
        if exact:
            add("absent_exact", new, exact)
        if near:
            add("absent_near", new, near)
        if fall:
            add("absent_match", new, fall, 0)
            if exact:
                add("absent_exact_or_match", new, exact + fall, len(exact))
    if any(not c.isascii() for c in "né€ßñ" if c not in used):
        if exact:
            add("accented_exact", accented, exact)
        add("accented_match", accented, fall, 0)
    if len(words) >= 3 and rng.random() < 0.4:
        add("append_right", text + " " + other("abcde"), anchor="right")
        add("replace_center", swap(other("abcdefgh")), anchor="center")
    return out
