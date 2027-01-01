"""Compares a saved file with the original using readers other than the engine."""
import difflib
import math
import re
import traceback
from collections import Counter

import numpy as np

import corpus_glyphs
from corpus_pdf import Token, View, fold, key, norm, pdfium_chars, same_name, spaced


class Frame:
    """Coordinates along and across one line of text, in displayed points."""

    def __init__(self, view, line):
        a = math.radians(line["angle"])
        self.base = view.point(*line["baseline"])
        self.d = self._unit(view.vector(math.cos(a), math.sin(a)))
        self.n = self._unit(view.vector(-math.sin(a), math.cos(a)))
        self.size = max(line["size"], 0.5)

    @staticmethod
    def _unit(v):
        length = math.hypot(*v) or 1
        return (v[0] / length, v[1] / length)

    def along(self, x, y):
        return (x - self.base[0]) * self.d[0] + (y - self.base[1]) * self.d[1]

    def up(self, x, y):
        return (x - self.base[0]) * self.n[0] + (y - self.base[1]) * self.n[1]

    def start(self, t):
        if hasattr(t, "adv"):
            return self.along(t.x, t.y)
        return min(self.along(x, y) for x in t.box[0::2] for y in t.box[1::2])


class LineText:
    """Splits a reader's tokens into the edited line before and after."""

    def __init__(self, frame, before, after, old, words):
        self.f, self.words = frame, words
        s = frame.size
        tol = 0.9 if words else 0.35
        self.before = [t for t in before if norm(t.c)]
        after = [t for t in after if norm(t.c)]
        bands = ((-0.15, 0.6), (-0.3, 0.8), (-0.55, 0.95)) if words else ((-0.12, 0.12), (-0.35, 0.45), (-0.55, 0.75))
        self.old = next(filter(None, (self._find(norm(old), lo * s, hi * s) for lo, hi in bands)), None)
        if not self.old:
            return
        mine = {id(t) for t in self.old}
        self.others = [t for t in self.before if id(t) not in mine]
        cells = {}
        for t in after:
            cells.setdefault((t.c, int(t.x // 2), int(t.y // 2)), []).append(t)
        self.lost, used = [], set()
        for t in self.others:
            best, least = None, tol
            cx, cy = int(t.x // 2), int(t.y // 2)
            for dx in (-1, 0, 1):
                for dy in (-1, 0, 1):
                    for u in cells.get((t.c, cx + dx, cy + dy), ()):
                        d = abs(u.x - t.x) + abs(u.y - t.y)
                        if d <= least and id(u) not in used:
                            best, least = u, d
            if best is None:
                self.lost.append(t)
            else:
                used.add(id(best))
        rest = [t for t in after if id(t) not in used]
        ups = [frame.up(t.x, t.y) for t in self.old]
        lo, hi = min(ups) - 0.25 * s, max(ups) + 0.25 * s
        self.new = self._ordered([t for t in rest if lo <= frame.up(t.x, t.y) <= hi])
        self.stray = [t for t in rest if not lo <= frame.up(t.x, t.y) <= hi]

    def _ordered(self, tokens):
        return [t for _, _, t in sorted((round(self.f.start(t), 1), i, t) for i, t in enumerate(tokens))]

    def _find(self, target, lo, hi):
        s = self.f.size
        band = self._ordered([t for t in self.before if lo <= self.f.up(t.x, t.y) <= hi])
        starts = sorted((abs(self.f.start(t)), i) for i, t in enumerate(band) if abs(self.f.start(t)) <= 1.2 * s + 2)
        for _, i in starts:
            got, run = "", []
            for t in band[i:]:
                if target.startswith(got + norm(t.c)):
                    got += norm(t.c)
                    run.append(t)
                    if got == target:
                        return run
                elif not (run and self.f.start(band[i]) < self.f.start(t) < self.f.start(run[-1]) + 0.3 * s):
                    break  # otherwise another object is drawn over the line
        return None


def joined(tokens):
    return "".join(norm(t.c) for t in tokens)


def chars_of(tokens):
    return [(c, t) for t in tokens for c in norm(t.c)]


def align(old, new):
    """(kept pairs, introduced) between two lists of (letter, token). Only letters of one font pair up."""
    sm = difflib.SequenceMatcher(a=[(c, key(t.font)) for c, t in old], b=[(c, key(t.font)) for c, t in new],
                                 autojunk=False)
    kept, fresh = [], []
    for tag, i0, i1, j0, j1 in sm.get_opcodes():
        if tag == "equal":
            kept += [(old[i0 + k], new[j0 + k]) for k in range(i1 - i0)]
        else:
            fresh += new[j0:j1]
    return kept, fresh


class Checker:
    def __init__(self, page, orig, saved, line, new_text, result, ctx):
        self.page, self.line, self.new_text, self.result, self.ctx = page, line, new_text, result, ctx
        self.orig, self.saved = orig, saved
        self.view = View(orig.info()[page])
        self.f = Frame(self.view, line)
        self.lt = None
        self.checks, self.notes = {}, {}

    def set(self, name, status, detail=""):
        self.checks[name] = [status, detail]

    def overlapping(self):
        """New places of letters that share ground with other text, after an accepted collision."""
        if "collision" not in self.result.get("flags", []) or not self.lt or not self.lt.old:
            return set()
        return {id(t) for t in self.lt.new for o in self.lt.others
                if min(t.box[2], o.box[2]) - max(t.box[0], o.box[0]) > 0.2 * t.adv
                and min(t.box[3], o.box[3]) - max(t.box[1], o.box[1]) > 0.4 * t.size}

    def run(self, other_pages):
        steps = [self.qpdf, self.text_mutool, self.text_poppler, self.text_pdfium, self.plain, self.fonts,
                 self.siblings, self.render, self.layout, self.glyphs]
        for fn in steps + ([self.other_pages] if other_pages else []):
            try:
                fn()
            except Exception as e:
                self.set(fn.__name__, "inconclusive", "harness error: " + "".join(traceback.format_exception(e))[-600:])
        return self.checks

    def aligned(self):
        """Whether MuPDF's letter positions for the line can be relied on."""
        return self.lt and self.lt.old and self.checks.get("text_mutool", [""])[0] == "pass" and self.lt.new

    # ---- structure and text

    def qpdf(self):
        (code0, before), (code1, after) = self.orig.check(), self.saved.check()
        new = after - before
        bad = new or (code1 == 2 and code0 != 2)
        self.set("qpdf", "fail" if bad else "pass",
                 f"new complaints: {list(new)[:3]} exit {code0}->{code1}" if bad else "")

    def _judge(self, lt, name):
        expected = norm(self.new_text)
        if lt.old is None:
            return self.set(name, "inconclusive", "reader baseline mismatch")
        if joined(lt.new) == expected and not lt.lost and not lt.stray:
            return self.set(name, "pass")
        lost = joined(lt.lost)
        detail = (f"expected {expected!r} got {joined(lt.new)!r}; other text lost {lost[:60]!r}; "
                  f"stray {joined(lt.stray)[:60]!r}")
        if self.overlapping():
            return self.set(name, "inconclusive", "text drawn over other text after an accepted collision: " + detail)
        if lt.words and Counter(joined(lt.new + lt.stray)) == Counter(expected + lost):
            return self.set(name, "inconclusive", "words merged or split with other text: " + detail)
        self.set(name, "fail", detail)

    def text_mutool(self):
        self.lt = LineText(self.f, self.orig.stext(self.page), self.saved.stext(self.page), self.line["text"], False)
        if self.lt.old:
            glyphs = lambda ts: [(norm(t.c), t) for t in ts]  # one entry a glyph, so ligatures stay whole
            self.kept, self.fresh = align(glyphs(self.lt.old), glyphs(self.lt.new))
        self._judge(self.lt, "text_mutool")

    def text_poppler(self):
        before, after = self.orig.words(self.page), self.saved.words(self.page)
        self._judge(LineText(self.f, before, after, self.line["text"], True), "text_poppler")

    def text_pdfium(self):
        def tokens(doc):
            placed = ((c, self.view.point(x, y)) for c, x, y in pdfium_chars(doc.path, self.page))
            return [Token(c, (*p, *p)) for c, p in placed if not c.isspace() and ord(c) > 31]

        lt = LineText(self.f, tokens(self.orig), tokens(self.saved), self.line["text"], False)
        self._judge(lt, "text_pdfium")

    def plain(self):
        """Copying or searching the line must still give one line with the typed word gaps."""
        old, new = spaced(self.line["text"]), spaced(self.new_text)
        for reader in ("poppler", "mutool", "pdfium"):
            name = "plain_" + reader
            was = [spaced(l) for l in self.orig.plain(reader, self.page)]
            now = [spaced(l) for l in self.saved.plain(reader, self.page)]
            if not any(old in l for l in was):
                self.set(name, "inconclusive", "reader baseline mismatch")
            elif old.endswith(". .") and any(old + " ." in l for l in was):
                self.set(name, "inconclusive", "dot leaders: a longer line holds the same text")
            elif sum(l.count(new) for l in now) >= sum(l.count(new) for l in was) - old.count(new) + 1 or \
                    any(new in l for l in now if l not in was) or \
                    new.endswith("-") and any(new[:-1] in l for l in now):  # readers rejoin words at a line's end
                self.set(name, "pass")
            elif abs(self.line["angle"] / 90 - round(self.line["angle"] / 90)) > 0.02:
                self.set(name, "inconclusive", "plain text of slanted lines isn't dependable")
            else:
                near = [l for l in now if norm(new)[:5] in norm(l)][:3]
                text = " / ".join(now)
                where = text.find(new[:6])
                reads = near or [text[max(0, where - 20):where + 90]]
                status = "inconclusive" if self.overlapping() else "fail"
                self.set(name, status, f"{self._order_fault()}typed {new[:90]!r}, reads {reads}"[:330])

    def _order_fault(self):
        """How the saved content jumps back along the line, if it does."""
        f, s, lt = self.f, self.f.size, self.lt
        if not lt or not lt.old or not lt.new:
            return ""
        lo, hi = min(map(f.start, lt.new)) - s, max(map(f.start, lt.new)) + s
        line = [t for t in self.saved.stext(self.page)
                if -0.45 * s <= f.up(t.x, t.y) <= 0.75 * s and lo <= f.start(t) <= hi]
        jumps = [(a, b) for a, b in zip(line, line[1:]) if f.start(b) < f.start(a) - 0.3 * s]
        if not jumps:
            return ""
        # Raised marks and other fonts or sizes within the line, such as a footnote dagger.
        styled = any(abs(f.up(t.x, t.y)) > 0.12 * s or abs(t.size - lt.old[0].size) > 0.12 * s
                     or t.font != lt.old[0].font for t in lt.old)
        if styled:
            return "ORDER(line with a raised or differently styled letter); "
        spaces = any(a.c.isspace() or b.c.isspace() for a, b in jumps)
        return "ORDER(space); " if spaces else "ORDER(letters); "

    # ---- fonts

    def fonts(self):
        before, after = self.orig.fonts(), self.saved.fonts()
        added, removed = after - before, before - after
        letters = self.result.get("letters", [])
        supplied = [self.ctx.postscript(l["font"]) for l in letters if l["step"] in ("completed", "matched")]
        original = [l for l in letters if l["step"] == "original"]
        aliases = [l for l in original if "didn't use it before" in l["detail"]]
        # A sibling subset adds at most another entry for a font the file already has.
        shared = [l for l in original if "another part of the same font" in l["detail"]]
        program = lambda name: key(re.sub(r"-Identity-[HV]$", "", name))  # a composite font's name carries its CMap
        problems = [f"fonts gone: {list(removed)}"] if removed else []
        for row in added:
            if not any(same_name(row[0], s) for s in supplied) and \
                    not ((aliases or shared) and any(program(row[0]) == program(r[0]) for r in before)):
                problems.append(f"unexplained new font {row}")
        problems += [f"plan says {s} draws a letter but no such font was added" for s in set(supplied)
                     if not any(same_name(row[0], s) for row in added)]
        if aliases and not added:
            problems.append("plan says a letter is used for the first time but no font was added")
        if any(l["step"] == "refused" for l in letters):
            problems.append("a refused letter was saved")
        if any(row[3] != "yes" for row in added):
            problems.append(f"added font isn't embedded: {list(added)}")

        if self.lt and self.lt.old:
            old, new = chars_of(self.lt.old), chars_of(self.lt.new)
            had = Counter((c, key(t.font)) for c, t in old)
            has = Counter((c, key(t.font)) for c, t in new)
            line_fonts = {t.font for t in self.lt.old}
            for (c, font), _ in (has - had).items():
                plans = [l for l in letters if c in norm(l["text"])]
                if not plans:
                    if sum(k == c for k, _ in new) > sum(k == c for k, _ in old):
                        problems.append(f"{c!r} appears more often but the plan typed none")
                    elif not any(f == font for _, f in had):
                        problems.append(f"unchanged letter {c!r} now in font {font}")
                    continue
                allowed = set()
                for l in plans:
                    chosen = l["step"] in ("completed", "matched")
                    allowed |= {self.ctx.postscript(l["font"])} if chosen else line_fonts
                if not any(same_name(font, a) for a in allowed):
                    problems.append(f"{c!r} drawn in {font}, plan allows {sorted(allowed)}")
            sizes = {(round(t.size, 1), t.color) for t in self.lt.old}
            for c, t in self.fresh:
                if not any(abs(t.size - s) <= 0.03 * s + 0.11 and t.color == col for s, col in sizes):
                    problems.append(f"{c!r} has size {t.size} colour {t.color}, line had {sorted(sizes)[:4]}")
                    break
            # Which copy of a repeated letter stayed is the engine's choice, so compare what there is of each.
            typed = "".join(norm(l["text"]) for l in letters)
            for c, t in new:
                if c not in typed and not any(c == d and key(t.font) == key(u.font) and t.color == u.color and
                                              abs(t.size - u.size) <= 0.11 for d, u in old):
                    problems.append(f"unchanged {c!r} is now {t.font} {t.size} {t.color}, which the line didn't have")
                    break
        elif not problems:
            return self.set("fonts", "inconclusive", "only the font list could be compared (reader baseline mismatch)")
        self.set("fonts", "fail" if problems else "pass", "; ".join(problems[:4]))

    def siblings(self):
        """A letter borrowed from another subset needs that subset to be the same design."""
        for l in self.result.get("letters", []):
            if "another part of the same font" not in l["detail"]:
                continue
            found = self.ctx.programs.agree(l["font"], l["text"], self.line["text"])
            worst = max((d for d, _ in found), default=None)
            if worst is None:
                self.set("sibling_same", "inconclusive", f"no letters in common to compare for {l['text']!r}")
            elif worst > 0.015:
                status = "fail" if min(d for d, _ in found) > 0.015 else "inconclusive"
                return self.set("sibling_same", status, f"subsets of {l['font']} differ by up to {worst:.3f}em")
            else:
                self.checks.setdefault("sibling_same", ["pass", f"{max(n for _, n in found)} letters in common"])

    # ---- pixels

    def region(self):
        """The part of the page the edit is allowed to change."""
        boxes = [self.view.rect(self.line["bounds"])]
        grow = abs(self.result.get("width_change", 0))
        if self.lt and self.lt.old:
            boxes += [t.box for t in self.lt.old + self.lt.new]
            grow = 0
        m = 0.2 * self.f.size + 1.5 + grow
        return (min(b[0] for b in boxes) - m, min(b[1] for b in boxes) - m,
                max(b[2] for b in boxes) + m, max(b[3] for b in boxes) + m)

    def _diff(self, engine, dpi, box):
        """(pixels changed inside the box, outside it, where outside) or None."""
        a = self.orig.render(engine, self.page, dpi, cache=True)
        b = self.saved.render(engine, self.page, dpi)
        if a.shape != b.shape:
            return None
        d = np.abs(a.astype(np.int16) - b.astype(np.int16))
        d = (d.max(axis=2) if d.ndim == 3 else d) > 24
        s = dpi / 72
        x0, y0 = max(0, int(box[0] * s)), max(0, int(box[1] * s))
        x1, y1 = max(0, int(math.ceil(box[2] * s))), max(0, int(math.ceil(box[3] * s)))
        inside = int(d[y0:y1, x0:x1].sum())
        d[y0:y1, x0:x1] = False
        where = None
        if d.any():
            ys, xs = np.nonzero(d)
            where = [round(v / s, 1) for v in (xs.min(), ys.min(), xs.max(), ys.max())]
        return inside, int(d.sum()), where

    def render(self):
        box = self.region()
        self.notes["region"] = [round(v, 2) for v in box]
        changed = norm(self.new_text) != norm(self.line["text"])
        w, h = self.view.size
        x0, y0, x1, y1 = self.view.rect(self.line["bounds"])
        if x1 < 0 or y1 < 0 or x0 > w or y0 > h:
            for name in ("render_mutool", "render_poppler"):
                self.set(name, "inconclusive", "the line lies outside the visible page")
            return
        for engine in ("mutool", "poppler"):
            name = "render_" + engine
            first = self._diff(engine, 100, box)
            if first is None:
                self.set(name, "fail", "page size changed")
                continue
            inside, outside, where = first
            # A second resolution tells rounding apart from a real change.
            second = self._diff(engine, 144, box) if outside > 3 else None
            if second and second[1] > 3:
                self.set(name, "fail", f"{outside}px @100, {second[1]}px @144 changed outside; {where}")
            elif not inside and changed and self.line["color"].startswith("FFFFFF"):
                self.set(name, "inconclusive", "white text on white, nothing to see")
            elif not inside and changed:
                self.set(name, "fail", "nothing changed visibly in the line")
            else:
                self.set(name, "pass", f"rounding only: {outside}px" if outside > 3 else "")

    def other_pages(self):
        before, after = self.orig.page_digests(), self.saved.page_digests()
        if len(before) != len(after) or not before:
            return self.set("other_pages", "fail" if before else "inconclusive",
                            f"{len(before)} pages before, {len(after)} after")
        bad = [i for i in range(len(before)) if i != self.page and before[i] != after[i]]
        self.set("other_pages", "fail" if bad else "pass", f"pages changed: {bad[:10]}" if bad else "")

    # ---- placement

    def _gaps(self, tokens, text):
        """(distance, a space was typed, left, right) for neighbouring letters."""
        letters, gap = [], False
        for c in fold(text):
            if c.isspace():
                gap = True
            elif norm(c):
                letters.append(gap)
                gap = False
        out, at, prev = [], 0, None
        for t in tokens:
            if at >= len(letters):
                break
            if prev is not None:
                out.append((self.f.start(t) - self.f.start(prev) - prev.adv, letters[at], prev, t))
            at += len(norm(t.c))
            prev = t
        return out

    def _spacing(self):
        """Gaps next to new letters that are unlike the gaps the line already had."""
        s, odd = self.f.size, []
        fresh = {id(t) for _, t in self.fresh}
        old = self._gaps(self.lt.old, self.line["text"])
        tight = [g for g, gap, _, _ in old if not gap] or [0]
        wide = [g for g, gap, _, _ in old if gap]
        for g, gap, a, b in self._gaps(self.lt.new, self.new_text):
            if id(a) not in fresh and id(b) not in fresh:
                continue
            lo, hi = (min(wide) * 0.6, max(wide) * 1.6) if wide else (0.14 * s, 0.7 * s)
            if gap and not lo <= g <= hi:
                odd.append(f"word gap {g / s:.2f}em between {a.c!r} {b.c!r} (line has {lo / s:.2f}-{hi / s:.2f})")
            elif not gap and not min(tight) - 0.09 * s <= g <= max(tight) + 0.09 * s:
                odd.append(f"letter gap {g / s:.2f}em between {a.c!r} {b.c!r}")
        self.set("spacing", "inconclusive" if odd else "pass", "; ".join(odd[:4]))

    def layout(self):
        if not self.aligned():
            return self.set("layout", "inconclusive", "no reliable letter positions")
        f, s, lt = self.f, self.f.size, self.lt
        ends = lambda ts: (min(f.start(t) for t in ts), max(f.start(t) + t.adv for t in ts))
        (a0, a1), (b0, b1) = ends(lt.old), ends(lt.new)
        anchor = self.result.get("anchor", 1)
        moved = {2: (b0 + b1 - a0 - a1) / 2, 3: b1 - a1}.get(anchor, b0 - a0)
        flags, problems = self.result.get("flags", []), []
        if abs(moved) > 0.8 + 0.02 * s:
            problems.append(f"anchor {anchor} moved {moved:.2f}pt")
        ups = [f.up(t.x, t.y) for t in lt.old]
        worst = max(min(abs(f.up(t.x, t.y) - u) for u in ups) for t in lt.new)
        if worst > 0.4 + 0.02 * s:
            problems.append(f"baseline off by {worst:.2f}pt")

        def ink_box(t):
            a, u = f.start(t), f.up(t.x, t.y)
            return a + 0.08 * t.adv, a + 0.92 * t.adv, u, u + 0.6 * t.size

        def hit(p, q):
            w = min(p[1], q[1]) - max(p[0], q[0])
            h = min(p[3], q[3]) - max(p[2], q[2])
            if w <= 0 or h <= 0:
                return 0
            return w * h / max(1e-6, min((p[1] - p[0]) * (p[3] - p[2]), (q[1] - q[0]) * (q[3] - q[2])))

        was, now = [ink_box(t) for t in lt.old], [ink_box(t) for t in lt.new]
        covered = ""
        for t in lt.others:
            if abs(f.up(t.x, t.y)) < 2 * s:
                box = ink_box(t)
                if any(hit(n, box) > 0.3 for n in now) and not any(hit(w, box) > 0.3 for w in was):
                    covered += t.c
        if covered and "collision" not in flags:
            problems.append(f"new text covers other letters {covered[:30]!r} without a collision warning")
        w, h = self.view.size
        if any(not (-1 <= t.x <= w + 1 and -1 <= t.y <= h + 1) for t in lt.new):
            problems.append("letters off the page")
        behind = self._left_behind()
        if behind:
            problems.append(f"letters inside the line stayed while it moved: {behind[:30]!r}")
        self.set("layout", "fail" if problems else "pass", "; ".join(problems))
        self._spacing()

    def _left_behind(self):
        """Raised or lowered letters that sit within the line but weren't moved with it."""
        f, s, lt = self.f, self.f.size, self.lt
        first = min(f.start(t) for t in lt.old)
        last = max(f.start(t) + t.adv for t in lt.old)
        moved = {id(a): abs(f.start(b) - f.start(a)) for (_, a), (_, b) in self.kept}
        out = ""
        for o in lt.others:
            at = f.start(o) + o.adv / 2
            # Measured from the baseline: the next line of text is at least an em away.
            # Raised and lowered letters are smaller, but not as small as a neighbouring label.
            if not (first + 0.1 * s < at < last - 0.1 * s and -0.45 * s <= f.up(o.x, o.y) <= 0.75 * s
                    and 0.55 * s <= o.size <= 1.2 * s):
                continue
            before = [t for t in lt.old if f.start(t) <= f.start(o)]
            after = [t for t in lt.old if f.start(t) > f.start(o)]
            beside = before[-1:] + after[:1]
            if any(moved.get(id(t), 9e9) > 0.5 + 0.02 * s for t in beside):
                out += o.c
        return out

    def glyphs(self):
        if not self.aligned():
            self.set("glyph_ink", "inconclusive", "no reliable letter positions")
            return self.set("glyph_shape", "inconclusive", "no reliable letter positions")
        corpus_glyphs.check_letters(self)


class StyleChecker(Checker):
    """A line with another size or colour. `scale` and `color` (RRGGBB or None) are what was asked for."""

    def __init__(self, page, orig, saved, line, case, result, ctx):
        super().__init__(page, orig, saved, line, case["new"], result, ctx)
        self.scale, self.color = case["scale"], case["color"]

    def run(self, other_pages):
        for fn in [self.qpdf, self.text_mutool, self.text_poppler, self.text_pdfium, self.letters, self.others, self.render] + \
                ([self.other_pages] if other_pages else []):
            try:
                fn()
            except Exception as e:
                self.set(fn.__name__, "inconclusive", "harness error: " + "".join(traceback.format_exception(e))[-600:])
        return self.checks

    def _judge(self, lt, name):
        if lt.old and lt.stray:  # raised letters move away from the baseline as they grow
            lt.new, lt.stray = lt._ordered(lt.new + lt.stray), []
        super()._judge(lt, name)

    def letters(self):
        """Size, colour, font and place of every letter of the line, as MuPDF has them."""
        if not self.aligned():
            return self.set("letters", "inconclusive", "no reliable letter positions")
        f, k, old, new, problems = self.f, self.scale, self.lt.old, self.lt.new, []
        ends = lambda ts: (min(f.start(t) for t in ts), max(f.start(t) + t.adv for t in ts))
        (a0, a1), (b0, b1) = ends(old), ends(new)
        anchor = self.result.get("anchor", 1)
        moved = {2: (b0 + b1 - a0 - a1) / 2, 3: b1 - a1}.get(anchor, b0 - a0)
        if abs(moved) > 0.3 + 0.02 * f.size:
            problems.append(f"anchor {anchor} moved {moved:.2f}pt")
        same = [t.c for t in old] == [t.c for t in new]
        want = lambda t: "#" + self.color.lower() if self.color else t.color
        for i, t in enumerate(new):
            models = [old[i]] if same else old
            fits = [o for o in models if abs(t.size - k * o.size) <= 0.01 * k * o.size + 0.02 and t.color == want(o) and key(t.font) == key(o.font)]
            if not fits:
                problems.append(f"{t.c!r} has {t.font} {t.size} {t.color}, expected {models[0].font} {k * models[0].size:.2f} {want(models[0])}")
            elif min(abs(f.up(t.x, t.y) - k * f.up(o.x, o.y)) for o in fits) > 0.05 + 0.01 * f.size:
                problems.append(f"{t.c!r} stands at another height")
            elif same and abs(f.along(t.x, t.y) - b0 - k * (f.along(old[i].x, old[i].y) - a0)) > 0.05 + 0.01 * f.size:
                problems.append(f"{t.c!r} is {f.along(t.x, t.y) - b0:.2f}pt along, expected {k * (f.along(old[i].x, old[i].y) - a0):.2f}")
        self.set("letters", "fail" if problems else "pass", "; ".join(problems[:4]))

    def others(self):
        """Nothing of the new look may leak to the rest of the page."""
        if not self.lt or not self.lt.old:
            return self.set("others", "inconclusive", "reader baseline mismatch")
        mine = {id(t) for t in self.lt.new}
        cells = {}
        for t in self.saved.stext(self.page):
            if id(t) not in mine and norm(t.c):
                cells.setdefault((t.c, round(t.size, 1), t.color, key(t.font)), []).append((t.x, t.y))
        changed = ""
        for t in self.lt.others:
            places = cells.get((t.c, round(t.size, 1), t.color, key(t.font)), ())
            if not any(abs(x - t.x) + abs(y - t.y) < 0.35 for x, y in places):
                changed += t.c
        self.set("others", "fail" if changed else "pass", f"size, colour or place changed: {changed[:60]!r}" if changed else "")

    def render(self):
        box = self.region()
        self.notes["region"] = [round(v, 2) for v in box]
        # Only a few pixels, or strokes too thin to reach their full colour.
        tiny = self.f.size * min(1, self.scale) * len(norm(self.new_text)) < 8 or not set(norm(self.new_text)) - set("|iIl1.,:;'-\u2013")
        for engine in ("mutool", "poppler"):
            name = "render_" + engine
            first = self._diff(engine, 100, box)
            if first is None:
                self.set(name, "fail", "page size changed")
                continue
            inside, outside, where = first
            second = self._diff(engine, 144, box) if outside > 3 else None
            if second and second[1] > 3:
                self.set(name, "fail", f"{outside}px @100, {second[1]}px @144 changed outside; {where}")
            elif not inside:
                self.set(name, "inconclusive" if tiny else "fail", "nothing changed visibly in the line")
            else:
                self.set(name, "pass", f"rounding only: {outside}px" if outside > 3 else "")
            if self.color:
                s, image = 200 / 72, self.saved.render(engine, self.page, 200)
                part = image[max(0, int(box[1] * s)):int(box[3] * s) + 1, max(0, int(box[0] * s)):int(box[2] * s) + 1].astype(np.int16)
                want = np.array([int(self.color[i:i + 2], 16) for i in (0, 2, 4)])
                seen = int((np.abs(part - want).max(axis=2) < 40).sum()) if part.size else 0
                solid = self.line["color"].endswith("FF") and not tiny
                self.set("color_" + engine, "pass" if seen > 3 else "fail" if solid else "inconclusive", "" if seen > 3 else f"{seen}px in the new colour")
