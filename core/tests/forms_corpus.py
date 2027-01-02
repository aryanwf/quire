#!/usr/bin/env python3
"""Fills in every field of public forms with Quire and checks the results with other programs.

usage: forms_corpus.py QUIRE WORK_DIR FILE_OR_FOLDER... [--only NAME] [--font FILE]

Needs qpdf, mutool and poppler; pypdf is used if it is there. Every form is filled in four times: with plain text, with
accents and signs, with long text and paragraphs, and with letters most fonts lack, for which --font is the picked
font. Prints one line per file and round, and writes WORK_DIR/results.json and WORK_DIR/table.md.
"""
import argparse
import json
import re
import subprocess
import sys
import time
import unicodedata
from collections import Counter
from pathlib import Path

ROUNDS = {
    "plain": ("Anna Smith 42", "Anna Smith 42\n12 Main Street"),
    "awkward": ("Zoë Müller-Åß €5 “ok” (a\\b)", "Zoë Müller-Åß €5\n\n  “ok” (a\\b)\nÇa & là"),
    "long": ("The quick brown fox jumps over the lazy dog, then twice more around the old house by the river",
             " ".join(["The quick brown fox jumps over the lazy dog."] * 12)),
    "foreign": ("Łódź Ελλάς Привет", "Łódź\nΕλλάς Привет"),
}
BUTTON_ROUNDS = {"plain", "long"}


def run(args, timeout=900):
    try:
        return subprocess.run([str(a) for a in args], capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(args, 124, b"", b"timed out")


def quire(tool, *args):
    r = run([tool, *args])
    try:
        return json.loads(r.stdout.decode("utf-8", "replace"), strict=False)
    except ValueError:
        return {"status": "crashed", "message": f"exit {r.returncode}: " + r.stderr.decode("utf-8", "replace")[-200:], "widgets": []}


def wishes(widgets, round_name):
    """What to fill in, by widget number. One widget per field."""
    out, seen = {}, set()
    single, several = ROUNDS[round_name]
    for w in widgets:
        if not w["can_fill"] or w["field"] in seen:
            continue
        kind = w["type"]
        if kind == "text":
            value = several if "multiline" in w["flags"] else single
            if w["max_length"]:
                value = value[:w["max_length"]]
        elif kind in ("dropdown", "list"):
            if "custom_text" in w["flags"] and round_name == "awkward":
                value = single
            elif not w["options"]:
                continue
            else:
                value = w["options"][len(w["options"]) // 2 if round_name == "plain" else -1][0]
                if "|" in value or "\n" in value:
                    continue
        elif round_name not in BUTTON_ROUNDS:
            continue
        elif kind == "radio":
            group = [v for v in widgets if v["field"] == w["field"]]
            w = group[-1 if round_name == "plain" else 0]
            value = "on"
        else:
            value = "off" if w["on"] else "on"
        seen.add(w["field"])
        out[w["widget"]] = value
    return out


def fill(tool, src, dst, values, extra, work):
    dst.unlink(missing_ok=True)
    wish = work / "wish.txt"
    wish.write_text("".join(f"#{n}={v}".replace("\n", "\\n") + "\n" for n, v in values.items()))
    return quire(tool, "fill", src, dst, f"@{wish}", "--skip", *extra)


def split(tool, src, dst, values, extra, work, refused, failed):
    """Fills in what can be filled in, and finds out which fields can't."""
    todo, good = [dict(values)], {}
    while todo:
        part = todo.pop()
        r = fill(tool, src, dst, part, extra, work)
        if r["status"] == 0 and not r.get("skipped"):
            good.update(part)
        elif len(part) == 1:
            (refused if r["status"] in (5, 6) else failed).append((next(iter(part)), r["status"], r.get("message", "")))
        else:
            items = list(part.items())
            todo += [dict(items[:len(items) // 2]), dict(items[len(items) // 2:])]
    return fill(tool, src, dst, good, extra, work) if good else None


def bare(text):
    """Letters without spaces, and with the spellings that programs choose freely made equal."""
    text = unicodedata.normalize("NFKC", text).replace("\u00ad", "-").replace("\u2010", "-")
    return "".join(c for c in text if not c.isspace())


def by_mutool(path, page):
    """Places as on a page without /UserUnit, which Quire's engine leaves out of account."""
    letters = []
    unit = 1
    info = run(["qpdf", "--json=2", "--json-key=pages", "--json-key=qpdf", path]) if b"/UserUnit" in path.read_bytes() else None
    if info:
        m = re.search(rb'"/UserUnit": ([0-9.]+)', info.stdout)
        unit = float(m[1]) if m else 1
    r = run(["mutool", "draw", "-q", "-F", "stext", "-o", "-", path, page + 1])
    for m in re.finditer(r'<char quad="([^"]*)" x="([^"]*)" y="([^"]*)"[^>]* c="([^"]*)"', r.stdout.decode("utf-8", "replace")):
        q = [float(v) for v in m[1].split()]
        c = (m[4].replace("&quot;", '"').replace("&apos;", "'").replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&"))
        c = re.sub(r"&#x([0-9a-f]+);", lambda k: chr(int(k[1], 16)), c)
        letters.append((sum(q[0::2]) / 4 / unit, sum(q[1::2]) / 4 / unit, c))
    return letters


def by_poppler(path, page):
    r = run(["pdftotext", "-bbox", "-f", page + 1, "-l", page + 1, path, "-"])
    words = []
    for m in re.finditer(r'<word xMin="([^"]*)" yMin="([^"]*)" xMax="([^"]*)" yMax="([^"]*)">(.*?)</word>', r.stdout.decode("utf-8", "replace")):
        text = m[5].replace("&quot;", '"').replace("&apos;", "'").replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")
        x0, y0, x1, y1 = (float(m[i]) for i in range(1, 5))
        words.append(((x0 + x1) / 2, (y0 + y1) / 2, text))
    return words


def inside(parts, view, grow=1):
    x0, y0, x1, y1 = view
    return bare("".join(t for x, y, t in parts if x0 - grow <= x <= x1 + grow and y0 - grow <= y <= y1 + grow))


def check(tool, src, dst, before, values, result, problems):
    """Counts of what other programs agree with."""
    n = Counter()
    was, now = run(["qpdf", "--check", src]).returncode, run(["qpdf", "--check", dst]).returncode
    n["qpdf ok"] = int(now == 0 or now <= was)
    if not n["qpdf ok"]:
        problems.append(f"qpdf --check says {now}, before {was}")
    after = quire(tool, "fields", dst)["widgets"]
    if len(after) != len(before):
        problems.append("the number of widgets changed")
        return n
    fields = {before[w]["field"]: (w, v) for w, v in values.items()}
    try:
        import pypdf
        raw = pypdf.PdfReader(str(dst)).get_fields() or {}
    except Exception:  # not there, or it can't read the file
        raw = {}
    pages = sorted({w["page"] for w in before if w["field"] in fields})
    empty_mu, empty_pop = {}, {}
    cache = {p: (by_mutool(dst, p), by_poppler(dst, p)) for p in pages[:12]}
    for p in pages[:12]:
        empty_mu[p], empty_pop[p] = by_mutool(src, p), by_poppler(src, p)
    for b, a in zip(before, after):
        if b["field"] not in fields:
            if (a["value"], a["on"]) != (b["value"], b["on"]):
                problems.append(f"{b['name']} changed, though it wasn't filled in")
            continue
        widget, value = fields[b["field"]]
        if b["type"] in ("checkbox", "radio"):
            n["buttons"] += 1
            if b["widget"] == widget and a["on"] != (value == "on"):
                problems.append(f"{b['name']} isn't {value}")
            continue
        n["texts"] += 1
        if a["value"] != value:
            problems.append(f"{b['name']} reads {a['value']!r}")
        if b["name"] in raw and b["type"] == "text":
            v = raw[b["name"]].get("/V")
            n["pypdf asked"] += 1
            n["pypdf ok"] += str(v).replace("\r", "\n") == value
        if b["type"] == "list" or b["page"] not in cache or "too_long" in result["flags"] and b["type"] == "text" and len(value) > 20:
            continue
        # What was in the box before belongs to the page, unless it was the field's own value.
        for name, found, old in (("mutool", *(c[b["page"]] for c in ({p: m for p, (m, _) in cache.items()}, empty_mu))),
                                 ("poppler", *(c[b["page"]] for c in ({p: m for p, (_, m) in cache.items()}, empty_pop)))):
            n[name + " asked"] += 1
            text, want = inside(found, b["view"]), bare(value)
            if "too_long" in result["flags"] and len(text) > 2 and not Counter(text) - Counter(want):
                n[name + " cut"] += 1
            elif Counter(want) - Counter(text):
                n[name + " differs"] += 1
                problems.append(f"{name} shows {text[:60]!r} in {b['name']}, not {want[:60]!r}")
    return n


def main():
    p = argparse.ArgumentParser()
    p.add_argument("tool")
    p.add_argument("work")
    p.add_argument("files", nargs="+")
    p.add_argument("--only")
    p.add_argument("--font", default="/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
    a = p.parse_args()
    tool, work = Path(a.tool).resolve(), Path(a.work)
    work.mkdir(parents=True, exist_ok=True)
    files = []
    for f in map(Path, a.files):
        files += sorted(f.glob("*.pdf")) if f.is_dir() else [f]
    results = []
    for src in files:
        if a.only and a.only not in src.name:
            continue
        form = quire(tool, "fields", src)
        if form["status"] != 0 or not form["widgets"]:
            results.append({"file": src.stem, "round": "-", "kind": form.get("kind"), "message": form.get("message"), "status": form["status"]})
            print(src.stem, form["status"], form.get("message"), flush=True)
            continue
        for name in ROUNDS:
            values = wishes(form["widgets"], name)
            row = {"file": src.stem, "round": name, "kind": form["kind"], "widgets": len(form["widgets"]), "asked": len(values)}
            if values:
                dst, start = work / f"{src.stem}.{name}.pdf", time.time()
                extra = ["--font", a.font, "--match", "0"] if name == "foreign" else []
                refused, failed, problems = [], [], []
                r = fill(tool, src, dst, values, extra, work)
                row["seconds"] = round(time.time() - start, 2)
                refused += [(n, 5, m) for n, m in r.get("skipped", [])]
                left = {n: v for n, v in values.items() if n not in {x[0] for x in refused}}
                if r["status"] != 0 and left:
                    r = split(tool, src, dst, left, extra, work, refused, failed)
                left = {n: v for n, v in values.items() if n not in {x[0] for x in refused + failed}}
                row.update(refused=len(refused), failed=len(failed), filled=len(left) if r and r["status"] == 0 else 0)
                row["reasons"] = Counter(re.sub("“[^“]{1,2}”", "a letter", m) for _, _, m in refused + failed).most_common(5)
                if r and r["status"] == 0:
                    row.update(flags=r["flags"], letters=r["letters_checked"], outside=r["pixels_outside"])
                    row.update(check(tool, src, dst, form["widgets"], left, r, problems))
                elif left:
                    problems.append(f"together: {r['status'] if r else '-'} {r['message'] if r else ''}")
                row["problems"] = problems
            results.append(row)
            print(json.dumps({k: v for k, v in row.items() if v not in (0, [], None)}, ensure_ascii=False)[:700], flush=True)
    (work / "results.json").write_text(json.dumps(results, ensure_ascii=False, indent=1))
    columns = ["file", "round", "widgets", "asked", "filled", "refused", "failed", "letters", "qpdf ok", "mutool asked", "mutool cut", "mutool differs", "poppler asked", "poppler cut",
               "poppler differs", "pypdf asked", "pypdf ok", "seconds"]
    lines = ["| " + " | ".join(columns) + " |", "|" + "---|" * len(columns)]
    for r in results:
        lines.append("| " + " | ".join(str(r.get(c, "")) for c in columns) + " |")
    (work / "table.md").write_text("\n".join(lines) + "\n")
    broken = [r for r in results if r.get("failed") or r.get("problems")]
    print(f"{len(files)} files, {sum(r.get('filled', 0) for r in results)} fields filled in, {sum(r.get('refused', 0) for r in results)} refused, "
          f"{sum(r.get('failed', 0) for r in results)} failed the check, {len(broken)} rounds with something to look at")
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
