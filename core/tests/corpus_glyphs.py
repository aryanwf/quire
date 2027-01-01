"""Judges the shapes on a rendered page, independently of text extraction."""
import math
from collections import defaultdict
from functools import lru_cache

import numpy as np
from fontTools.ttLib import TTFont
from PIL import Image, ImageDraw, ImageFont
from scipy.ndimage import binary_dilation, find_objects, gaussian_filter, label, map_coordinates

from corpus_fonts import generic
from corpus_pdf import key, norm

PX = 40  # pixels per em of a patch
BELOW, ABOVE, SIDE = 0.35, 1.0, 0.04
SHIFT = 3


# ---- patches

def patch(img, scale, origin, d, n, em, adv, offset=(0, 0)):
    """The pixels around one letter, upright, 40 per em.

    origin, d (along the line) and n (towards the ascenders) are in page points;
    scale is pixels per point of img.
    """
    width, height = max(4, int(round((adv / em + 2 * SIDE) * PX))), int((BELOW + ABOVE) * PX)
    u = ((np.arange(width) + 0.5) / PX - SIDE) * em
    v = (ABOVE - (np.arange(height) + 0.5) / PX) * em
    uu, vv = np.meshgrid(u, v)
    x = (origin[0] + d[0] * uu + n[0] * vv) * scale - 0.5 - offset[0]
    y = (origin[1] + d[1] * uu + n[1] * vv) * scale - 0.5 - offset[1]
    return map_coordinates(img, [y, x], output=np.float32, order=1, mode="nearest", prefilter=False)


def cleaned(img, graphics, scale, origin, d, n, em, adv, bg, offset=(0, 0)):
    """A patch with the rules and boxes of the original page removed."""
    p = patch(img, scale, origin, d, n, em, adv, offset)
    before, outside = graphics
    where = (scale, origin, d, n, em, adv)
    other = (patch(outside, *where) > 200) & (np.abs(patch(before, *where) - bg) > 60)
    return np.where(binary_dilation(other), bg, p) if other.any() else p


def background(img, scale, box):
    x0, y0, x1, y1 = (int(max(0, v * scale)) for v in box)
    part = img[y0:y1 + 1, x0:x1 + 1]
    return float(np.bincount(part.ravel(), minlength=256).argmax()) if part.size else 255.0


def ink(p, bg):
    """Darkness relative to the background, 0 to 1."""
    a = np.clip(np.abs(p - bg) / 255.0, 0, 1)
    # Tails of the lines above and below reach into the patch from its edges.
    parts, count = label(a > 0.25, structure=np.ones((3, 3)))
    if count:
        high, low = int((ABOVE - 0.45) * PX), int((ABOVE + 0.1) * PX)
        for i, where in enumerate(find_objects(parts), 1):
            rows = where[0]
            if rows.start <= 1 and rows.stop <= high or rows.stop >= a.shape[0] - 1 and rows.start >= low:
                a = np.where(binary_dilation(parts == i, iterations=2), 0, a)
    return gaussian_filter(a, 0.8)


def visibility(core, raw):
    """Share of a letter's strokes that still differ in tone from their surroundings."""
    w = min(core.shape[1], raw.shape[1])
    mask, raw = core[:, :w], raw[:, :w]
    ring = binary_dilation(mask, iterations=4) & ~binary_dilation(mask, iterations=2)
    if not ring.any() or not mask.any():
        return 1.0
    stands_out = np.abs(raw - np.median(raw[ring])) > 35
    return max(float(stands_out[np.roll(mask, (dy, dx), (0, 1))].mean())
               for dy in range(-SHIFT, SHIFT + 1) for dx in range(-SHIFT, SHIFT + 1))


def correlate(a, b):
    """Best normalised correlation of two ink patches under small shifts."""
    w = max(a.shape[1], b.shape[1])
    a = np.pad(a, ((SHIFT, SHIFT), (SHIFT, SHIFT + w - a.shape[1])))
    b = np.pad(b, ((0, 0), (0, w - b.shape[1])))
    nb = np.linalg.norm(b)
    if nb < 1e-3:
        return 0.0
    windows = np.lib.stride_tricks.sliding_window_view(a, b.shape)
    dots = np.einsum("ijkl,kl->ij", windows, b, optimize=True)
    norms = np.sqrt(np.einsum("ijkl,ijkl->ij", windows, windows, optimize=True))
    return float((dots / np.maximum(norms * nb, 1e-6)).max())


# ---- reference shapes from font files

@lru_cache(maxsize=64)
def _font(path):
    return ImageFont.truetype(path, PX * 4)


def drawn_by(path, ch, width):
    """The patch a font file gives for a letter."""
    try:
        h = int((BELOW + ABOVE) * PX)
        img = Image.new("L", (width * 4, h * 4), 0)
        ImageDraw.Draw(img).text((SIDE * PX * 4, ABOVE * PX * 4), ch, font=_font(path), fill=255, anchor="ls")
        return gaussian_filter(np.asarray(img.resize((width, h), Image.BOX), np.float32) / 255.0, 0.8)
    except Exception:
        return None


@lru_cache(maxsize=512)
def reference_set(path, width):
    made = ((c, drawn_by(path, c, width)) for c in ALPHABET[:95])
    return [(c, p) for c, p in made if p is not None]


def shape(p):
    """Ink box normalised to 32x32, plus its placement in em."""
    ys, xs = np.nonzero(p > 0.25)
    if not len(ys):
        return None
    part = p[ys.min():ys.max() + 1, xs.min():xs.max() + 1]
    img = np.asarray(Image.fromarray(part.astype(np.float32), "F").resize((32, 32), Image.BILINEAR))
    img = gaussian_filter(img, 1.0)
    img = img - img.mean()
    img /= max(np.linalg.norm(img), 1e-6)
    aspect = (xs.max() - xs.min() + 1) / (ys.max() - ys.min() + 1)
    return img, aspect, ABOVE - ys.min() / PX, ABOVE - (ys.max() + 1) / PX


def distance(a, b):
    return ((1 - float((a[0] * b[0]).sum())) + 0.35 * abs(np.log(a[1] / b[1]))
            + 0.8 * (abs(a[2] - b[2]) + abs(a[3] - b[3])))


ALPHABET = ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.,:;!?()[]{}+-=/*%&@#$'\"<>_|"
            "ÀÁÂÄÃÅÇÈÉÊËÌÍÎÏÑÒÓÔÖÕØÙÚÛÜÝàáâäãåçèéêëìíîïñòóôöõøùúûüýÿßæœÆŒ€£¥§°µ¿¡Ωπ")
TWINS = [set(s) for s in ("Il1|", "O0", "-‐‑–—−_", "'’‘ˈ", "\"“”", "xX×", "oO°º", "cC", "sS", "vV", "wW", "zZ",
                          ".·∙", ",‚", "uU", "pP")]


def alike(a, b):
    return a == b or any(a in t and b in t for t in TWINS)


@lru_cache(maxsize=1)
def _general_shapes():
    out = []
    for path in generic():
        for ch in ALPHABET:
            p = drawn_by(path, ch, int(1.3 * PX))
            s = shape(p) if p is not None else None
            if s:
                out.append((ch, s))
    return out


def recognise(p, ch):
    """(rank of ch, its distance, the closest other letter, its distance) among ordinary fonts."""
    s = shape(p)
    if s is None:
        return None
    best = {}
    for c, r in _general_shapes():
        best[c] = min(best.get(c, 1e9), distance(s, r))
    if ch not in best:
        return None
    others = sorted((d, c) for c, d in best.items() if not alike(c, ch))
    return 1 + sum(d < best[ch] for d, c in others), best[ch], others[0][1], others[0][0]


# ---- what one document offers for comparison

class Context:
    def __init__(self, page_count, programs=None):
        self.page_count, self.programs = page_count, programs
        self.supplied = []
        self.advances = {}
        self.patches = {}

    def postscript(self, name):
        """The name a supplied font goes by inside a PDF."""
        path = self.supplied_path(name)
        return next((ps for p, ps, *_ in self.supplied if p == path), name)

    def supplied_path(self, name):
        for path, ps, *_ in (s for s in self.supplied if not s[0].endswith(".pfb")):
            names = [ps]
            try:
                table = TTFont(path, lazy=True)["name"]
                names += [table.getDebugName(4) or "", table.getDebugName(6) or "",
                          f"{table.getDebugName(1)} {table.getDebugName(2)}"]
            except Exception:
                pass
            if any(key(name) == key(n) for n in names):
                return path
        # A family name alone means its regular cut.
        for path, *_ in self.supplied:
            table = None if path.endswith(".pfb") else TTFont(path, lazy=True)["name"]
            if table and key(name) == key(table.getDebugName(1) or "") and table.getDebugName(2) == "Regular":
                return path
        return None


class Templates:
    """Patches of the letters the original already draws in one font."""

    def __init__(self, ctx, doc, page, like, frame, dpi):
        """like: a letter whose font, size and colour the references have to share."""
        self.ctx, self.doc, self.page, self.f, self.dpi = ctx, doc, page, frame, dpi
        self.font, self.size, self.color = like.font, like.size, like.color
        self.cache = ctx.patches.setdefault(
            (page, like.font, like.color, dpi, round(frame.d[0], 2), round(frame.d[1], 2)), {})
        self.here = self._tokens(page)

    def _tokens(self, page):
        out = defaultdict(list)
        for t in self.doc.stext(page):
            if t.font != self.font or t.color != self.color or t.size < 0.7 * self.size or len(norm(t.c)) != 1 \
                    or t.adv < 0.02 * t.size:
                continue  # another weight, colour, size, or a ligature
            ux, uy = t.quad[2] - t.quad[0], t.quad[3] - t.quad[1]
            if (ux * self.f.d[0] + uy * self.f.d[1]) / (math.hypot(ux, uy) or 1) >= 0.99 and len(out[norm(t.c)]) < 3:
                out[norm(t.c)].append(t)
        return out

    def _patches(self, c, tokens, page):
        if (c, page) not in self.cache:
            img = self.doc.render("mutool", page, self.dpi, gray=True, cache=True)
            static, sc, made = self.doc.graphics(page, self.dpi), self.dpi / 72, []
            for t in tokens:
                bg = background(img, sc, t.box)
                p = ink(cleaned(img, static, sc, (t.x, t.y), self.f.d, self.f.n, t.size, t.wide, bg), bg)
                if (p > 0.2).sum() > 8:  # hidden and painted-over copies are no reference
                    made.append(p)
                self.ctx.advances[(self.font, c)] = t.adv / t.size
            self.cache[(c, page)] = made
        return self.cache[(c, page)]

    def get(self, c):
        if c in self.here:
            return self._patches(c, self.here[c], self.page)
        for p in sorted(range(self.ctx.page_count), key=lambda p: abs(p - self.page))[1:5]:
            found = self._tokens(p).get(c)
            if found:
                return self._patches(c, found, p)
        return []

    def items(self):
        made = ((c, self._patches(c, ts, self.page)) for c, ts in self.here.items())
        return [(c, p) for c, p in made if p]


# ---- the checks on letters

def _dpi(size):
    return int(max(100, min(600, round(72 * PX / size / 50) * 50)))


def check_letters(ch):
    """Sets glyph_ink, glyph_shape and completed_same on a checker that has aligned the line's letters."""
    f, lt = ch.f, ch.lt
    w, h = ch.view.size
    dpi = int(min(_dpi(f.size), 72 * math.sqrt(22e6 / max(w * h, 1))))
    sc = dpi / 72
    before = ch.orig.render("mutool", ch.page, dpi, gray=True, cache=True)
    after = ch.saved.render("mutool", ch.page, dpi, gray=True)
    box = ch.region()
    bg = background(after, sc, box)
    x, y = max(0, int(box[0] * sc)), max(0, int(box[1] * sc))
    cw, chh = max(8, int((box[2] - box[0]) * sc) + 2), max(8, int((box[3] - box[1]) * sc) + 2)
    region = (x, y, cw, chh)
    # Each renderer as (name, original page, saved page, where its pixel 0 is).
    renderers = [("mutool", before, after, (0, 0)),
                 ("poppler", ch.orig.render("poppler", ch.page, dpi, gray=True, region=region),
                  ch.saved.render("poppler", ch.page, dpi, gray=True, region=region), (x, y))]
    static = ch.orig.graphics(ch.page, dpi)

    def advance(t):
        return t.wide if t.wide > 0.02 * t.size else 0.5 * t.size

    def cut(img, t, offset):
        return cleaned(img, static, sc, (t.x, t.y), f.d, f.n, t.size, advance(t), bg, offset)

    # What counts as inked depends on how dark this line's letters come out: pale text is still text.
    solid_ink = {}
    for engine, original, _, offset in renderers:
        peaks = [float(ink(cut(original, t, offset), bg).max()) for t in lt.old[:40]]
        solid_ink[engine] = max(0.05, min(0.3, 0.45 * float(np.percentile(peaks, 80))))
    if not any((ink(cut(before, t, (0, 0)), bg) > solid_ink["mutool"]).sum() > 4 for t in lt.old[:40]):
        ch.set("glyph_ink", "inconclusive", f"the original line can't be seen either (colour {ch.line['color']})")
        ch.set("glyph_shape", "inconclusive", "the original line can't be seen")
        return
    fresh = [(c, t) for c, t in ch.fresh if norm(t.c)]
    inkless = [f"{c!r} ({engine})" for c, t in fresh for engine, _, saved, offset in renderers
               if (ink(cut(saved, t, offset), bg) > solid_ink[engine]).sum() < 6]
    flags, suspects, moved, unsure = ch.result.get("flags", []), [], [], []

    # Every letter that stays must be as visible as it was, in both renderers.
    lowest = 1.0
    for engine, original, saved, offset in renderers:
        for (c, a), (_, b) in ch.kept:
            old_patch, new_patch = cut(original, a, offset), cut(saved, b, offset)
            was = ink(old_patch, float(np.median(old_patch)))
            if (was > 0.35).sum() <= 3:
                continue  # it couldn't be seen before either
            now = ink(new_patch, float(np.median(new_patch)))
            score = correlate(was, now)
            if score >= 0.95:
                continue
            # A letter over a picture still stands out from what is around it; a clipped one doesn't.
            core = was > max(0.35, 0.6 * float(was.max()))
            raw = patch(saved, sc, (b.x, b.y), f.d, f.n, b.size, advance(b), offset)
            then = patch(original, sc, (a.x, a.y), f.d, f.n, a.size, advance(a), offset)
            visible = visibility(core, raw) / max(visibility(core, then), 0.3)
            crowded = "collision" in flags and (now > 0.35).sum() > 1.3 * (was > 0.35).sum()
            lowest = min(lowest, visible)
            if visible < 0.8 and score < 0.9 and not crowded:
                inkless.append(f"unchanged {c!r} only {visible:.0%} visible ({engine})")
            elif score < 0.85:
                # A fraction of a pixel moves a thin letter's score a lot, so only a low one counts.
                (moved if score < 0.7 and c.isalnum() else unsure).append(f"unchanged {c!r} looks different ({score:.2f}, {engine})")
    ch.notes["least_visible"] = round(lowest, 2)
    ch.set("glyph_ink", "fail" if inkless else "pass", ", ".join(inkless[:8]))

    letters, seen, over = ch.result.get("letters", []), set(), ch.overlapping()
    for c, t in fresh:
        if (c, t.font) in seen or len(norm(t.c)) != 1:
            continue
        seen.add((c, t.font))
        p = ink(cut(after, t, (0, 0)), bg)
        # A letter that now lies across a rule or picture loses those strokes to the clean-up above.
        raw = ink(patch(after, sc, (t.x, t.y), f.d, f.n, t.size, advance(t)), bg)
        if "collision" in flags and np.abs(raw - p).sum() > 5:
            over = over | {id(t)}
        templates = Templates(ch.ctx, ch.orig, ch.page, t, f, dpi)
        own = [correlate(p, q) for q in templates.get(c)]
        plan = next((l for l in letters if c in norm(l["text"])), None)
        if own:
            best = max(own)
            rival = max(((correlate(p, q[0]), k) for k, q in templates.items() if not alike(k, c)), default=(0, ""))
            # Full stops and commas are a few pixels, so their scores swing more.
            if best < (0.78 if c.isalnum() else 0.6) or rival[0] > best + 0.03:
                # References picked off a page can be poor (halos, overprints): ask the ordinary fonts too.
                got = recognise(p, c)
                (unsure if id(t) in over or got and got[0] <= 2 else suspects).append(
                    f"{c!r} matches its own shape {best:.2f}, but {rival[1]!r} {rival[0]:.2f}")
            continue
        if plan and plan["step"] in ("completed", "matched"):
            path = ch.ctx.supplied_path(plan["font"])
            ref = drawn_by(path, t.c, p.shape[1]) if path else None
            if ref is not None:
                score = correlate(p, ref)
                other = max(((correlate(p, q), k) for k, q in reference_set(path, p.shape[1]) if not alike(k, c)),
                            default=(0, ""))
                if other[0] > score + 0.03 or score < 0.55:
                    suspects.append(f"{c!r} doesn't look like {plan['font']}'s ({score:.2f}, "
                                    f"{other[1]!r} {other[0]:.2f})")
                continue
        got = recognise(p, c)
        if got is None:
            unsure.append(f"{c!r}: nothing to compare with")
        elif got[0] > 4 and got[1] - got[3] > 0.1:
            unsure.append(f"{c!r} looks more like {got[2]!r} (rank {got[0]}, {got[1]:.2f} vs {got[3]:.2f})")
    # A glyph set with a negative determinant reads back right and looks back to front.
    mirrored = [c for c, t in fresh if (t.quad[2] - t.quad[0]) * (t.quad[5] - t.quad[1])
                - (t.quad[3] - t.quad[1]) * (t.quad[4] - t.quad[0]) < 0]
    if mirrored:
        suspects.insert(0, f"new letters drawn mirrored: {''.join(mirrored)!r}")
    # Moved letters that now cross something drawn are expected to differ once a collision was accepted.
    if "collision" in flags:
        unsure += moved
    else:
        suspects += moved
    ch.set("glyph_shape", "fail" if suspects else "inconclusive" if unsure else "pass",
           "; ".join((suspects or unsure)[:6]))
    _completed_same(ch)


def _completed_same(ch):
    """Whether a font said to complete the original really has its shapes and widths."""
    names = {l["font"] for l in ch.result.get("letters", []) if l["step"] == "completed"}
    if not names:
        return
    for name in names:
        # A line can mix weights: compare with its letters in the font of that name, if it has one.
        first = next((t for t in ch.lt.old if key(name).startswith(key(t.font))
                      and not key(name)[len(key(t.font)):].startswith(("bold", "ital", "obli"))), ch.lt.old[0])
        templates = Templates(ch.ctx, ch.orig, ch.page, first, ch.f, _dpi(ch.f.size))
        path = ch.ctx.supplied_path(name)
        if not path:
            ch.set("completed_same", "inconclusive", f"no file for {name}")
            continue
        scores, widths = [], []
        for c, items in templates.items()[:40]:
            ref = drawn_by(path, c, items[0].shape[1]) if c.isalnum() else None
            if ref is None:
                continue
            scores.append(correlate(items[0], ref))
            adv = ch.ctx.advances.get((first.font, c))
            if adv:
                widths.append(abs(adv - _font(path).getlength(c) / (PX * 4)))
        if len(scores) < 3:
            ch.set("completed_same", "inconclusive", f"only {len(scores)} letters to compare")
            continue
        score, width = float(np.median(scores)), float(np.median(widths)) if widths else 0
        ch.set("completed_same", "fail" if score < 0.85 or width > 0.012 else "pass",
               f"{name} against {first.font}: shape {score:.3f}, width diff {width:.4f}em, {len(scores)} letters")
