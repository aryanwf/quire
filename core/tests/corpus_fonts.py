"""Fonts to offer the engine, and what the font programs inside a PDF can draw."""
import base64
import io
import json
import logging
import os
import re
import tarfile
import tempfile
import urllib.request
from pathlib import Path

from fontTools import agl
from fontTools.cffLib import CFFFontSet
from fontTools.pens.boundsPen import BoundsPen
from fontTools.t1Lib import T1Font
from fontTools.ttLib import TTFont

from corpus_pdf import key, run, strip_tag

logging.getLogger("fontTools").setLevel(logging.ERROR)
FONT_DIR = Path(tempfile.gettempdir()) / "quire-corpus" / "fonts"
SYSTEM_DIR = Path("/usr/share/fonts")


def configure(downloads, installed):
    """Where to keep downloaded fonts, and where the installed ones are."""
    global FONT_DIR, SYSTEM_DIR
    FONT_DIR, SYSTEM_DIR = Path(downloads), Path(installed)



# ---- open-licence downloads

GOOGLE, CTAN = "https://github.com/google/fonts/raw/main/", "https://mirrors.ctan.org/fonts/"
DOWNLOADS = {
    GOOGLE + "ofl": "tajawal/Tajawal-{Regular,Medium,Bold} amiri/Amiri-{Regular,Bold,Italic} "
                    "tirodevanagarihindi/TiroDevanagariHindi-Regular montserrat/Montserrat%5Bwght%5D "
                    "gelasio/Gelasio%5Bwght%5D gelasio/Gelasio-Italic%5Bwght%5D "
                    "carlito/Carlito-{Regular,Bold,Italic,BoldItalic} caladea/Caladea-{Regular,Bold} "
                    "annapurnasil/AnnapurnaSIL-{Regular,Bold} roboto/Roboto%5Bwdth,wght%5D "
                    "roboto/Roboto-Italic%5Bwdth,wght%5D lato/Lato-{Regular,Bold} "
                    "sourcesans3/SourceSans3%5Bwght%5D ebgaramond/EBGaramond%5Bwght%5D",
    GOOGLE + "ufl": "ubuntucondensed/UbuntuCondensed-Regular",
    CTAN + "lm/fonts/opentype/public/lm": "lmroman10-{regular,bold,italic}.otf lmroman{8,12}-regular.otf "
                                          "lmmono10-regular.otf lmsans10-regular.otf",
    CTAN + "cm-unicode/fonts/otf": "cmun{rm,ci,bx,ti}.otf",
    CTAN + "amsfonts/pfb": "cm{r,bx,ti}10.pfb",
    CTAN + "tex-gyre/opentype": "texgyretermes-{regular,bold,italic}.otf texgyreheros-{regular,bold}.otf "
                                "texgyrecursor-regular.otf texgyreschola-{regular,bold}.otf",
    "https://github.com/trueroad/HaranoAjiFonts/raw/master": "HaranoAji{Mincho,Gothic}-Regular.otf",
    "https://github.com/liberationfonts/liberation-fonts/files/7261482": "liberation-fonts-ttf-2.1.5.tar.gz",
    "https://github.com/alerque/libertinus/releases/download/v7.040": "Libertinus-7.040.tar.xz"}


def _urls():
    for base, names in DOWNLOADS.items():
        for name in re.split(r" (?![^{]*})", names):
            m = re.match(r"(.*)\{(.*)\}(.*)", name)
            for part in m.group(2).split(",") if m and "%5B" not in name else [None]:
                full = name if part is None else m.group(1) + part + m.group(3)
                yield f"{base}/{full}" + ("" if re.search(r"\.(otf|pfb|gz|xz)$", full) else ".ttf")


def fetch():
    FONT_DIR.mkdir(parents=True, exist_ok=True)
    failed = []
    for url in _urls():
        name = urllib.request.unquote(url.rsplit("/", 1)[1])
        stamp = FONT_DIR / (name + ".done")
        if stamp.exists() or (FONT_DIR / name).exists():
            continue
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
            data = urllib.request.urlopen(req, timeout=120).read()
            if ".tar." not in name:
                (FONT_DIR / name).write_bytes(data)
                continue
            with tarfile.open(fileobj=io.BytesIO(data)) as tar:
                for m in tar.getmembers():
                    if m.isfile() and m.name.lower().endswith((".ttf", ".otf")):
                        (FONT_DIR / os.path.basename(m.name)).write_bytes(tar.extractfile(m).read())
            stamp.write_text("ok")
        except Exception as e:
            failed.append(f"{url}: {e}")
            print(f"font download failed: {url}: {e}")
    return failed


# ---- matching names

# Families that stand in for one that can't be had.
NEAR = {family: stand_ins.split() for stand_ins, families in {
    "carlito": "calibri", "caladea": "cambria", "liberationsans texgyreheros": "arial arialmt",
    "liberationserif texgyretermes": "timesnewroman", "texgyretermes liberationserif": "times",
    "texgyreheros nimbussans": "helvetica helveticaneue", "texgyrecursor nimbusmonops": "courier",
    "liberationmono": "couriernew", "dejavusans": "bitstreamverasans tahoma verdana lucidasans",
    "gelasio": "georgia", "c059 texgyreschola": "centuryschoolbook newcenturyschlbk",
    "nimbusroman texgyretermes": "nimbusromno9l", "nimbussans": "nimbussanl", "nimbusmonops": "nimbusmonl",
    "lmroman cmuserif": "cmr cmbx cmti", "lmmono": "cmtt", "cmuserif": "lmroman",
    "libertinusserif": "linlibertine linlibertineo", "libertinussans": "linbiolinum linbiolinumo",
    "linlibertine": "libertinusserif", "ebgaramond": "agaramondpro", "sourcesans3": "myriadpro segoeui",
    "dejavusansmono": "consolas", "texgyretermes": "timesltstd", "texgyreheros": "helveticaltstd",
    "haranoajimincho": "hiraminpron", "haranoajigothic": "hirakakupro"}.items() for family in families.split()}


def split_name(name):
    """(family, bold, italic) from a PostScript or PDF font name."""
    low = strip_tag(name).lower()
    bold = bool(re.search(r"bold|demi|black|heavy|cmbx|medi(?!um)|(?<![a-z])bd(?![a-z])|blk|_700wght", low))
    italic = bool(re.search(r"ital|obli|-it$|cmti|cmsl|-obl|oi$|ob$", low))
    fam = re.sub(r"_\d+wght", "", re.split(r"[-,]", low)[0])
    if fam != "nimbusmonops":
        fam = re.sub(r"(psmt|mt|ps)$", "", fam)
    fam = re.sub(r"(bolditalic|italic|bold|regular|medium|light|semibold)$", "", fam) or fam
    m = re.match(r"^(cmr|cmbx|cmti|cmtt|lmroman|lmsans|lmmono)\d+", fam)
    if m:
        fam = m.group(1)
        bold, italic = bold or fam == "cmbx", italic or fam == "cmti"
    return re.sub(r"[^a-z0-9]", "", fam), bold, italic


def plainness(face, bold, italic):
    """Sort key: the wanted style first, the unadorned cut of it before its variants."""
    name = face[1].lower()
    odd = any(w in name for w in ("light", "thin", "hairline", "condensed", "black", "medium", "semi"))
    return face[3] != bold, face[4] != italic, odd, len(name), name


class FontSet:
    def __init__(self):
        self.fonts = []  # (path, psname, family, bold, italic)
        for p in sorted([*FONT_DIR.rglob("*"), *SYSTEM_DIR.rglob("*")]):
            if p.suffix.lower() not in (".ttf", ".otf", ".pfb"):
                continue
            try:
                ps = p.stem.upper() if p.suffix.lower() == ".pfb" else \
                    TTFont(p, lazy=True)["name"].getDebugName(6) or p.stem
            except Exception:
                continue
            self.fonts.append((str(p), ps, *split_name(ps)))

    def family(self, fam):
        got = [f for f in self.fonts if f[2] == fam]
        if not got:
            # Some producers prefix the name ("DrhchpLato") or shorten it.
            fam = {"tirodevahindi": "tirodevanagarihindi"}.get(fam, fam)
            got = [f for f in self.fonts if len(f[2]) > 3 and fam.endswith(f[2]) and len(fam) - len(f[2]) <= 6]
        return got

    def exact(self, name):
        """Every style of the same family, the matching style first."""
        fam, b, i = split_name(name)
        return sorted(self.family(fam), key=lambda f: plainness(f, b, i))[:6]

    def near(self, name):
        """Wrong style or version of the same family, then clones."""
        fam, b, i = split_name(name)
        out = [f for f in self.family(fam) if (f[3], f[4]) != (b, i)][:3]
        out += [f for f in self.family(fam) if (f[3], f[4]) == (b, i) and f[0].startswith(str(FONT_DIR))][:2]
        for other in NEAR.get(fam, []):
            out += sorted(self.family(other), key=lambda f: plainness(f, b, i))[:2]
        return out[:6]

    def fallback(self, name):
        fam, b, i = split_name(name)
        low = name.lower()
        if re.search(r"courier|mono|consol|cmtt", low):
            want = "dejavusansmono"
        elif re.search(r"times|roman|serif|cmr|cmbx|cmti|garamond|georgia|cambria|minion|libertine|schoolbook|mincho",
                       low) and not re.search(r"sans|helvetica|arial", low):
            want = "texgyretermes" if self.family("texgyretermes") else "nimbusroman"
        else:
            want = "dejavusans"
        return sorted(self.family(want) or self.family("dejavusans"), key=lambda f: plainness(f, b, i))[:1]


def generic():
    """A spread of ordinary faces, for judging a shape that has nothing else to be compared with."""
    want = ("DejaVuSans.ttf DejaVuSans-Bold.ttf DejaVuSans-Oblique.ttf DejaVuSerif.ttf DejaVuSerif-Bold.ttf "
            "DejaVuSerif-Italic.ttf NimbusRoman-Regular.otf NimbusRoman-Bold.otf NimbusRoman-Italic.otf "
            "NimbusSans-Regular.otf NimbusSans-Bold.otf NimbusMonoPS-Regular.otf Carlito-Regular.ttf "
            "lmroman10-regular.otf").split()
    found = {p.name: str(p) for root in (SYSTEM_DIR, FONT_DIR) for p in root.rglob("*") if p.name in want}
    return tuple(found[n] for n in want if n in found)


# ---- programs inside a PDF

def name_of(v):
    return v[1:] if isinstance(v, str) and v.startswith("/") else v


class Objects:
    """The file's objects, as qpdf writes them in JSON."""

    def __init__(self, path):
        r = run(["qpdf", "--json=2", "--json-stream-data=inline", "--decode-level=generalized", path], timeout=600)
        self.objects = json.loads(r.stdout.decode("utf-8", "replace"))["qpdf"][1]

    def get(self, v):
        if isinstance(v, str) and re.match(r"^\d+ \d+ R$", v):
            o = self.objects.get("obj:" + v, {})
            return o["stream"] if "stream" in o else o.get("value")
        return v

    def data(self, v):
        o = self.get(v)
        return base64.b64decode(o["data"]) if isinstance(o, dict) and "data" in o else None


def to_unicode(data):
    out = {}
    text = (data or b"").decode("latin-1")

    def uni(h):
        return bytes.fromhex(h if len(h) % 4 == 0 else h.zfill(4)).decode("utf-16-be", "replace")

    for block in re.findall(r"beginbfchar(.*?)endbfchar", text, re.S):
        out.update({int(a, 16): uni(b) for a, b in re.findall(r"<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>", block)})
    for block in re.findall(r"beginbfrange(.*?)endbfrange", text, re.S):
        for a, b, c in re.findall(r"<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*(<[0-9A-Fa-f]+>|\[[^\]]*\])", block):
            lo, hi = int(a, 16), int(b, 16)
            if hi - lo > 65535:
                continue
            if c.startswith("["):
                out.update({lo + k: uni(h) for k, h in enumerate(re.findall(r"<([0-9A-Fa-f]*)>", c)) if h})
            elif uni(c[1:-1]):
                base = uni(c[1:-1])
                out.update({lo + k: base[:-1] + chr(min(0x10FFFF, ord(base[-1]) + k)) for k in range(hi - lo + 1)})
    return out


def _outlines(kind, data):
    """({glyph name: ink box in em}, {unicode: glyph name}, names in order)."""
    umap, em = {}, 1000
    if kind == "truetype" or data[:4] in (b"OTTO", b"\0\1\0\0", b"true", b"ttcf"):
        font = TTFont(io.BytesIO(data), fontNumber=0)
        order, glyphs = font.getGlyphOrder(), font.getGlyphSet()
        em = font["head"].unitsPerEm if "head" in font else 1000
        for table in font["cmap"].tables if "cmap" in font else []:
            symbol = (table.platformID, table.platEncID) == (3, 0)
            try:
                for code, n in table.cmap.items():
                    if symbol and 0xF000 <= code <= 0xF0FF:
                        code -= 0xF000
                    if table.isUnicode() or symbol:
                        umap.setdefault(code, n)
            except Exception:
                pass
    elif kind == "cff":
        cff = CFFFontSet()
        cff.decompile(io.BytesIO(data), None)
        top = cff[cff.fontNames[0]]
        order, glyphs = top.charset, top.CharStrings
        em = 1 / top.FontMatrix[0] if getattr(top, "FontMatrix", None) else 1000
    else:
        t1 = T1Font.__new__(T1Font)  # the constructor only reads files
        t1.data, t1.encoding = data, "ascii"
        t1.parse()
        order, glyphs = list(t1.font["CharStrings"]), t1.getGlyphSet()
    boxes = {}
    for n in order:
        pen = BoundsPen(None if kind == "cff" else glyphs)
        try:
            glyphs[n].draw(pen)
        except Exception:
            continue
        if pen.bounds is not None:
            boxes[n] = tuple(v / em for v in pen.bounds)
        u = agl.toUnicode(n)
        if len(u) == 1 and not n.startswith("glyph"):
            umap.setdefault(ord(u), n)
    return boxes, umap, order


class Programs:
    """Per base font name: the letters with an outline in each embedded program."""

    def __init__(self, path):
        self.by_name, self.error = {}, None
        try:
            objs = Objects(path)
        except Exception as e:
            self.error = str(e)
            return
        self.objects = objs
        cache = {}
        for o in objs.objects.values():
            font = o.get("value")
            if isinstance(font, dict) and font.get("/Type") == "/Font" and \
                    font.get("/Subtype") not in ("/CIDFontType0", "/CIDFontType2"):
                self._add(objs, font, cache)

    def _add(self, objs, font, cache):
        base = re.sub(r"#([0-9A-Fa-f]{2})", lambda m: chr(int(m.group(1), 16)),
                      strip_tag(name_of(font.get("/BaseFont", ""))))
        entry = self.by_name.setdefault(base, {"letters": set(), "programs": [], "embedded": False, "unreadable": []})
        desc_font, cid = font, font.get("/Subtype") == "/Type0"
        if cid:
            kids = objs.get(font.get("/DescendantFonts")) or []
            desc_font = objs.get(kids[0]) if kids else {}
        desc = objs.get(desc_font.get("/FontDescriptor")) or {}
        data, kind = None, None
        for k, what in (("/FontFile", "type1"), ("/FontFile2", "truetype"), ("/FontFile3", "cff")):
            if k in desc:
                data, kind = objs.data(desc[k]), what
                if what == "cff" and objs.get(desc[k]).get("dict", {}).get("/Subtype") == "/OpenType":
                    kind = "truetype"
        if not data:
            return
        entry["embedded"] = True
        try:
            if data not in cache:
                cache[data] = _outlines(kind, data)
            boxes, umap, order = cache[data]
        except Exception as e:
            entry["unreadable"].append(f"{kind}: {type(e).__name__}: {e}")
            return
        letters = {chr(u): boxes[n] for u, n in umap.items() if n in boxes and u < 0x110000}
        uni = to_unicode(objs.data(font.get("/ToUnicode")))
        for text, n in self._mapped(objs, desc_font, cid, kind, data, uni, order):
            if len(text) == 1 and n in boxes:
                letters.setdefault(text, boxes[n])
        entry["letters"] |= set(letters)
        entry["programs"].append(letters)

    @staticmethod
    def _mapped(objs, desc_font, cid, kind, data, uni, order):
        """(letter, glyph name) pairs that follow from the file's codes rather than the program's own table."""
        if not cid:
            if kind != "truetype":
                return []
            try:
                tables = {(t.platformID, t.platEncID): t.cmap
                          for t in TTFont(io.BytesIO(data), fontNumber=0)["cmap"].tables}
            except Exception:
                return []
            mac, symbol = tables.get((1, 0), {}), tables.get((3, 0), {})
            return [(text, mac.get(c) or symbol.get(0xF000 + c) or symbol.get(c)) for c, text in uni.items()]
        gidmap, gids = desc_font.get("/CIDToGIDMap"), None
        if gidmap and gidmap != "/Identity":
            raw = objs.data(gidmap) or b""
            gids = [raw[i] << 8 | raw[i + 1] for i in range(0, len(raw) - 1, 2)]
        out = []
        for code, text in uni.items():
            if kind == "cff":
                out.append((text, "cid%05d" % code))
                if "cid%05d" % code not in order and code < len(order):
                    out.append((text, order[code]))
            else:
                g = gids[code] if gids is not None and code < len(gids) else code
                out.append((text, order[g] if g < len(order) else None))
        return out

    def get(self, name):
        for base, entry in self.by_name.items():
            if base == name or key(base) == key(name):
                return entry
        return None

    def agree(self, name, letter, line_text):
        """Among the subsets of one font, do those with this letter match those that drew the line?"""
        entry = self.get(name) or {"programs": []}
        owners = [p for p in entry["programs"] if letter in p]
        users = [p for p in entry["programs"] if p not in owners and set(line_text) & set(p)]
        results = []
        for a in owners:
            for b in users:
                common = [c for c in set(a) & set(b) if c.strip()]
                if common:
                    worst = sorted(max(abs(x - y) for x, y in zip(a[c], b[c])) for c in common)
                    results.append((worst[len(worst) // 2], len(common)))
        return results
