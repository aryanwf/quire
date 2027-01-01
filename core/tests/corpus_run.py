#!/usr/bin/env python3
"""Edits lines in every corpus document and checks each saved file with other readers.

    python3 corpus/fetch.py
    cmake -G Ninja -S core -B core/build && cmake --build core/build
    python3 core/tests/corpus_run.py                    # everything
    python3 core/tests/corpus_run.py --docs ID ...      # some documents
    python3 core/tests/corpus_run.py --resume           # keep finished documents
    python3 core/tests/corpus_run.py --styles           # other sizes and colours instead of other texts

Linux only. Needs qpdf, poppler-utils, mutool, node, Chromium and the Python packages
numpy, scipy, Pillow and fontTools. Open-licence fonts are downloaded on first use.
Saved files are kept only for failures, in --out, with before and after pictures;
--out/samples and --out/odd hold pictures to look at.
"""
import argparse
import hashlib
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path

os.environ.setdefault("OMP_NUM_THREADS", "1")
os.environ.setdefault("OPENBLAS_NUM_THREADS", "1")
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

import numpy as np
from PIL import Image, ImageDraw

from corpus_cases import Pools, choose_lines, make_cases, mark_forms, sample_pages, style_cases
from corpus_checks import Checker, StyleChecker
from corpus_fonts import FontSet, Programs, configure, fetch
from corpus_glyphs import Context
from corpus_pdf import ROOT, Document, View, norm

HERE = Path(__file__).resolve().parent
FILES = ROOT / "corpus" / "files"
ALLOW = {1: "collision", 2: "signature"}


def quire(cfg, args):
    try:
        r = subprocess.run([cfg["quire"], *args], capture_output=True, timeout=180)
    except subprocess.TimeoutExpired:
        return {"crash": "timeout"}
    out, err = r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")[-400:]
    try:
        data = json.loads(out, strict=False)
    except json.JSONDecodeError:
        data = {"crash": f"exit {r.returncode}: {err} {out[-200:]}"}
    if r.returncode < 0:
        data["crash"] = f"signal {-r.returncode}: {err}"
    data["stderr"] = err
    return data


def pictures(orig, saved, page, region, path, label, turn):
    """Before and after of the edited strip, in both renderers."""
    rows, s, pad = [], 200 / 72, 14
    x0, y0, x1, y1 = region
    for engine in ("poppler", "mutool"):
        for doc in (orig, saved):
            img = Image.fromarray(np.ascontiguousarray(doc.render(engine, page, 200)))
            box = (max(0, int((x0 - pad) * s)), max(0, int((y0 - pad) * s)),
                   min(img.width, int((x1 + pad) * s)), min(img.height, int((y1 + pad) * s)))
            part = img.crop(box).convert("RGB")
            rows.append(part.rotate(turn, expand=True, fillcolor=(255, 0, 255)) if abs(turn) > 1 else part)
    out = Image.new("RGB", (max(420, *(r.width for r in rows)), sum(r.height + 6 for r in rows) + 16), (255, 0, 255))
    ImageDraw.Draw(out).text((2, 2), label.encode("ascii", "replace").decode(), fill=(0, 0, 0))
    y = 16
    for r in rows:
        out.paste(r, (0, y))
        y += r.height + 6
    if out.width > 1600:
        out = out.resize((1600, int(out.height * 1600 / out.width)))
    out.save(path)


class DocumentRun:
    def __init__(self, cfg, entry):
        self.cfg, self.entry, self.id = cfg, entry, entry["id"]
        self.path = str(FILES / (self.id + ".pdf"))
        self.work = cfg["work"] / "docs" / self.id
        self.records, self.sampled, self.chrome = [], set(), set()
        self.odd = 0

    def record(self, case_id, page, kind, verdict, **more):
        return {"doc": self.id, "case": case_id, "page": page, "kind": kind, "verdict": verdict, "checks": {}, **more}

    def run(self):
        started = time.time()
        self.work.mkdir(parents=True, exist_ok=True)
        shutil.rmtree(self.cfg["qa"] / self.id, ignore_errors=True)
        for old in [*(self.cfg["qa"] / "samples").glob(self.id + "_p*"), *(self.cfg["qa"] / "odd").glob(self.id + "_p*")]:
            old.unlink()
        configure(self.cfg["fonts"], self.cfg["system_fonts"])
        rng = random.Random(f"{self.cfg['seed']}/{self.id}")
        count, fonts = self.entry["pages"], FontSet()
        self.orig = Document(self.path)
        lines, kinds, notes = {}, {}, []
        for p in range(count):
            data = quire(self.cfg, ["lines", self.path, str(p)])
            if "lines" not in data:
                self.records.append(self.record(f"p{p}-lines", p, "lines", "crash", message=str(data)[:500]))
            lines[p], kinds[p] = data.get("lines", []), data.get("kind", "?")
            for l in lines[p]:
                l["in_form"] = False
        programs = Programs(self.path)
        if programs.error:
            notes.append("font programs unreadable: " + programs.error)
        pages = sample_pages(count, lambda p: any(l["editable"] for l in lines[p]))
        if "form-xobject-text" in self.entry["categories"]:
            mark_forms(self.path, pages, lines, programs, self.work)
            notes.append(f"lines in forms on sampled pages: {sum(l['in_form'] for p in pages for l in lines[p])}")
        self.pools, self.ctx = Pools(self.orig, lines, programs), Context(count, programs)

        for p in pages:
            for line in choose_lines(lines[p], rng, self.cfg["lines"]):
                for case in style_cases(line, rng) if self.cfg["styles"] else make_cases(line, self.pools, rng, fonts):
                    case.update(id=f"p{p}-l{line['line']}-{case['kind']}", page=p)
                    self.records.append(self.safely(case, line))

        # Lines that must be refused, and pages with nothing to edit.
        seen = Counter()
        for p in [] if self.cfg["styles"] else rng.sample(range(count), count):
            for line in lines[p]:
                reason = line["reason"]
                if line["editable"] or seen[reason] >= 3:
                    continue
                seen[reason] += 1
                new = line["text"][1:] + "a" if seen[reason] % 2 else line["text"] + " a"
                offered = fonts.fallback(line["font"]) if seen[reason] == 3 else []
                case = {"id": f"p{p}-l{line['line']}-refusal", "page": p, "kind": "refusal", "new": new,
                        "fonts": offered, "match": 0 if offered else -1, "anchor": None}
                rec = self.safely(case, line)
                rec["reason"] = reason
                if rec.get("status") == 0:
                    rec["verdict"] = "fail"
                    rec["checks"]["must_refuse"] = ["fail", f"line marked {reason} was edited"]
                self.records.append(rec)
        for p in [p for p in range(count) if not lines[p] and not self.cfg["styles"]][:2]:
            out = self.work / f"p{p}-empty.pdf"
            data = quire(self.cfg, ["edit", self.path, str(p), "0", "abc", str(out)])
            bad = out.exists() or data.get("status") in (0, None) or "crash" in data
            self.records.append(self.record(f"p{p}-empty", p, "no_lines", "fail" if bad else "refused",
                                            status=data.get("status"), message=data.get("message", str(data)),
                                            reason=kinds[p] + " page"))
            self.records[-1]["checks"]["not_written"] = ["fail" if bad else "pass", ""]

        info = {"id": self.id, "pages": count, "sampled_pages": pages, "records": self.records, "notes": notes,
                "editable_lines": sum(l["editable"] for ls in lines.values() for l in ls),
                "page_kinds": dict(Counter(kinds.values())), "seconds": round(time.time() - started, 1),
                "line_reasons": dict(Counter(l["reason"] for ls in lines.values() for l in ls if not l["editable"]))}
        shutil.rmtree(self.work, ignore_errors=True)
        (self.cfg["work"] / "results" / (self.id + ".json")).write_text(json.dumps(info))
        return info

    def safely(self, case, line):
        try:
            return self.case(case, line)
        except Exception:
            return self.record(case["id"], case["page"], case["kind"], "harness_error",
                               message=traceback.format_exc()[-800:])

    def case(self, case, line):
        page, kind, new, fonts = case["page"], case["kind"], case["new"], case["fonts"]
        out = self.work / (case["id"] + ".pdf")
        args = ["edit", self.path, str(page), str(line["line"]), new, str(out)]
        for f in fonts:
            args += ["--font", f[0]]
        if case["match"] >= 0:
            args += ["--match", str(case["match"])]
        if case["anchor"]:
            args += ["--anchor", case["anchor"]]
        if case.get("scale", 1) != 1:
            args += ["--size", repr(line["size"] * case["scale"])]
        if case.get("color"):
            args += ["--color", case["color"]]
        rec = self.record(case["id"], page, kind, "", line=line["line"], old=line["text"], new=new, font=line["font"],
                          size=line["size"], angle=line["angle"], in_form=line["in_form"],
                          fonts=[f[0] for f in fonts], match=case["match"], args=args)
        checks = rec["checks"]
        data = quire(self.cfg, args)
        if data.get("status") == 6 and "crash" not in data:
            rec["needs_consent"], rec["consent_message"] = data.get("needs_consent"), data.get("message")
            if out.exists():
                checks["not_written"] = ["fail", "file written although consent was needed"]
                out.unlink()
            for bit, name in ALLOW.items():
                if data.get("needs_consent", 0) & bit:
                    args += ["--allow", name]
            data = quire(self.cfg, args)
        if "crash" in data:
            rec.update(status="crash", message=data["crash"], verdict="crash")
            return rec
        rec.update(status=data.get("status"), message=data.get("message", ""), flags=data.get("flags", []),
                   letters=data.get("letters", []), anchor=data.get("anchor"), plan_message=data.get("plan_message"),
                   width_change=data.get("width_change", 0))
        if rec["status"] != 0:
            checks["not_written"] = ["fail", "file written"] if out.exists() else ["pass", ""]
            if not rec["message"]:
                checks["reason_given"] = ["fail", "no reason"]
            rec["verdict"] = {3: "refused", 4: "refused", 5: "refused", 6: "needs_consent",
                              8: "undone"}.get(rec["status"], "error")
            if any(v[0] == "fail" for v in checks.values()):
                rec["verdict"] = "fail"
            out.unlink(missing_ok=True)
            return rec
        if not out.exists():
            checks["written"] = ["fail", "status 0 but no file"]
            rec["verdict"] = "fail"
            return rec
        self.judge(case, line, rec, out)
        out.unlink()
        return rec

    def judge(self, case, line, rec, out):
        """Runs every check on a saved file, and keeps what is needed to look at it."""
        page, kind, saved = case["page"], case["kind"], Document(out)
        self.ctx.supplied = case["fonts"]
        # Every page is compared for text in forms, and for one plain and one new-font edit per document.
        first = {name for name, hit in (("replace", kind == "replace"), ("font", bool(case["fonts"]))) if hit}
        everywhere = self.ctx.page_count > 1 and (line["in_form"] or bool(first - self.sampled))
        self.sampled |= first
        checker = StyleChecker(page, self.orig, saved, line, case, rec, self.ctx) if self.cfg["styles"] else \
            Checker(page, self.orig, saved, line, case["new"], rec, self.ctx)
        rec["checks"].update(checker.run(everywhere))
        rec.update(checker.notes)
        self.letter_in_font(rec)
        if "signature" in rec["args"] and "signed" not in rec["flags"]:
            rec["checks"]["signed_flag"] = ["fail", "consent for a signature without the flag"]
        if "off_page" in rec["flags"]:
            rec["checks"]["off_page_refused"] = ["fail", "saved although the plan says it leaves the page or frame"]
        failed = any(v[0] == "fail" for v in rec["checks"].values())
        rec["verdict"] = "fail" if failed else "applied"

        region = rec.get("region") or [round(v, 2) for v in checker.region()]
        try:
            label = f"{case['id']} {kind} -> {case['new'][:70]}"
            turn = math.degrees(math.atan2(checker.f.d[1], checker.f.d[0]))
            odd = any(rec["checks"].get(n, [""])[0] == "inconclusive" for n in ("spacing", "glyph_shape"))
            folder = None
            if failed:
                folder = self.cfg["qa"] / self.id
                folder.mkdir(parents=True, exist_ok=True)
                shutil.copy(out, folder / (case["id"] + ".pdf"))
                name = case["id"] + ".png"
            elif odd and self.odd < 3:
                self.odd += 1
                folder, name = self.cfg["qa"] / "odd", f"{self.id}_{case['id']}.png"
            elif kind not in self.sampled and random.Random(case["id"]).random() < 0.25:
                self.sampled.add(kind)
                folder, name = self.cfg["qa"] / "samples", f"{self.id}_{case['id']}.png"
            if folder:
                pictures(self.orig, saved, page, region, folder / name, label, turn)
        except Exception as e:
            rec["picture_error"] = str(e)

        # Chromium sees one plain edit, one with a new font and one failure per document.
        want = "font" if any(l["step"] in ("completed", "matched") for l in rec["letters"]) else "plain"
        slot = want if want not in self.chrome else "failed" if failed else None
        if slot and slot not in self.chrome:
            self.chrome.add(slot)
            copy = self.cfg["work"] / "chrome" / f"{self.id}_{case['id']}.pdf"
            shutil.copy(out, copy)
            rec["chrome_job"] = {"file": str(copy), "original": self.path, "page": page, "region": region}

    def letter_in_font(self, rec):
        """A letter said to come from the original font must really be in a program in the file."""
        typed = [l for l in rec["letters"] if l["step"] == "original" and l["text"].strip()
                 and "the font isn't in the file" not in l["detail"]]
        if not typed:
            return
        used, programs = self.pools.used(rec["font"]), self.pools.programs
        missing, unknown = [], []
        for l in typed:
            c = l["text"]
            if not norm(c) or all(x in used for x in c):
                continue
            entry = programs.get(l["font"]) or programs.get(rec["font"])
            if entry is None:
                unknown.append(c)
            elif entry["embedded"] and c not in entry["letters"]:
                (unknown if entry["unreadable"] or not entry["letters"] else missing).append(c)
        if missing:
            result = ["fail", f"reported original but no outline found for {missing} in {rec['font']}"]
        else:
            result = ["inconclusive", f"program can't be read for {unknown}"] if unknown else ["pass", ""]
        rec["checks"]["letter_in_font"] = result


def run_doc(cfg, entry):
    return DocumentRun(cfg, entry).run()


# ---- Chromium

def page_rect(img, ratio):
    """Left, top and height in pixels of the page in a viewer screenshot."""
    mask = np.abs(img.astype(np.int16) - img[2, 2].astype(np.int16)).max(axis=2) > 12
    cols = np.nonzero(mask.mean(axis=0) > 0.15)[0]
    if not len(cols):
        return None
    left, right = cols.min(), cols.max() + 1
    rows = np.nonzero(mask[:, left:right].mean(axis=1) > 0.9)[0]
    return (left, rows.min(), (right - left) / ratio) if len(rows) else None


def compare_shots(rec, x, y, page_size):
    rect = page_rect(x, page_size[0] / page_size[1])
    if not rect:
        return "inconclusive", "page not found in the screenshot"
    left, top, height = rect
    scale, r = height / page_size[1], rec["chrome_job"]["region"]
    d = np.abs(x.astype(np.int16) - y.astype(np.int16)).max(axis=2) > 40
    y0, y1 = max(0, int(top + r[1] * scale) - 4), int(top + r[3] * scale) + 5
    x0, x1 = max(0, int(left + r[0] * scale) - 4), int(left + r[2] * scale) + 5
    inside = int(d[y0:y1, x0:x1].sum())
    strip = max(int(d[y0:y1].sum()), int(d[:, x0:x1].sum()))  # across the page, or down it for upright lines
    visible = y0 < d.shape[0] and x0 < d.shape[1]
    d[y0:y1, x0:x1] = False
    outside = int(d.sum())
    if outside > 25 and "not_embedded" in rec["flags"] and outside + inside - strip <= 25:
        return "inconclusive", (f"{outside}px differ beside the line: the font isn't in the file and "
                                "Chromium's stand-in has other widths")
    if outside > 25:
        return "fail", f"{outside}px differ outside the edited line, {inside}px inside"
    if not inside and visible and norm(rec["new"]) != norm(rec["old"]):
        return "fail", "the edit doesn't show"
    return "pass", ""


def find_chromium():
    cached = sorted(Path.home().glob(".cache/ms-playwright/chromium-*/chrome-linux*/chrome"))
    return str(cached[-1]) if cached else shutil.which("chromium") or shutil.which("google-chrome")


def run_chrome(cfg, docs):
    shots = cfg["work"] / "shots"
    shots.mkdir(exist_ok=True)
    jobs, edits = {}, []
    for info in docs:
        for rec in info["records"]:
            job = rec.get("chrome_job")
            if not job or not Path(job["file"]).exists():
                continue
            before = f"{info['id']}_p{job['page']}_original"
            after = f"{info['id']}_{rec['case']}"
            for name, file in ((before, job["original"]), (after, job["file"])):
                jobs[name] = {"id": name, "file": file, "page": job["page"], "out": str(shots / (name + ".png"))}
            edits.append((info["id"], rec, before, after))
    done, batch = {}, list(jobs.values())
    for start in range(0, len(batch) if cfg["chromium"] else 0, 40):
        lines = "".join(json.dumps(j) + "\n" for j in batch[start:start + 40])
        r = subprocess.run(["nice", "node", str(HERE / "corpus_chrome.js"), cfg["chromium"]], input=lines.encode(),
                           capture_output=True, timeout=1800, env=dict(os.environ, TMPDIR=str(cfg["work"])))
        done.update({res["id"]: res for res in map(json.loads, r.stdout.decode().splitlines())})
        print(f"chromium {min(start + 40, len(batch))}/{len(batch)}", flush=True)
    kept = set()
    (cfg["qa"] / "chrome").mkdir(exist_ok=True)
    for docid, rec, before, after in edits:
        a, b = done.get(before), done.get(after)
        if not (a and b and a["ok"] and b["ok"]) or b["bytes"] < 8000:
            rec["checks"]["chromium"] = ["inconclusive", f"no screenshot: {a} {b}"]
            continue
        x, y = (np.asarray(Image.open(shots / (n + ".png")).convert("RGB")) for n in (before, after))
        job = rec["chrome_job"]
        status, detail = compare_shots(rec, x, y, View(Document(job["original"]).info()[job["page"]]).size)
        rec["checks"]["chromium"] = [status, detail]
        if status == "fail":
            rec["verdict"] = "fail"
            folder = cfg["qa"] / docid
            folder.mkdir(parents=True, exist_ok=True)
            shutil.copy(job["file"], folder / (rec["case"] + ".pdf"))
            shutil.copy(shots / (before + ".png"), folder / (rec["case"] + "_chrome_before.png"))
            shutil.copy(shots / (after + ".png"), folder / (rec["case"] + "_chrome_after.png"))
        if docid not in kept:  # one pair per document stays for looking at
            kept.add(docid)
            for n in (before, after):
                shutil.copy(shots / (n + ".png"), cfg["qa"] / "chrome" / (n + ".png"))


# ---- reporting

def table(head, rows):
    return ["", "| " + " | ".join(head) + " |", "|" + "---|" * len(head)] + \
        ["| " + " | ".join(str(c) for c in row) + " |" for row in rows]


def summarise(cfg, docs, meta):
    out = Path(cfg["results"])
    out.mkdir(parents=True, exist_ok=True)
    report = {"meta": meta, "documents": {}}
    totals, check_totals, unconfirmed, orders = Counter(), defaultdict(Counter), Counter(), defaultdict(set)
    refusals, undone, failures, rows = Counter(), defaultdict(Counter), [], []
    with open(out / "results.jsonl", "w") as jl:
        for info in sorted(docs, key=lambda d: d["id"]):
            count, per_check, reasons, undo, fails = Counter(), defaultdict(Counter), Counter(), Counter(), []
            for rec in info.pop("records"):
                jl.write(json.dumps({k: v for k, v in rec.items() if k != "chrome_job"}, ensure_ascii=False) + "\n")
                verdict, why = rec["verdict"], re.sub(r"“[^”]*”", "“…”", rec.get("message", ""))
                count.update(["tried", verdict] + ["asked_consent"] * bool(rec.get("needs_consent")))
                for name, (status, detail) in rec["checks"].items():
                    per_check[name][status] += 1
                    check_totals[name][status] += 1
                    if status == "fail" and detail.startswith("ORDER("):
                        orders[detail[6:detail.index(");")]].add((info["id"], rec["case"]))
                if verdict in ("refused", "needs_consent"):
                    reasons[why] += 1
                    refusals[rec["kind"] + " " + rec.get("reason", ""), why] += 1
                elif verdict == "undone":
                    undo[why] += 1
                    undone[why][info["id"]] += 1
                elif verdict != "applied":
                    bad = {k: v[1] for k, v in rec["checks"].items() if v[0] == "fail"} or rec.get("message")
                    fails.append({"case": rec["case"], "kind": rec["kind"], "failed": bad, "args": rec.get("args")})
                    failures.append(f"- `{info['id']}` {rec['case']}: {str(bad)[:400]}")
                count["saved"] += rec.get("status") == 0
                if rec.get("status") == 0 and "unconfirmed" in rec.get("flags", []):
                    unconfirmed.update(["saved", "glyph_shape " + rec["checks"].get("glyph_shape", ["not run"])[0]])
            report["documents"][info["id"]] = dict(info, counts=count, checks=per_check, refused=reasons,
                                                   undone=undo, failures=fails)
            totals.update(count)
            failing, unsure = (", ".join(f"{k} {v[s]}" for k, v in per_check.items() if v[s])
                               for s in ("fail", "inconclusive"))
            rows.append([info["id"], "yes" if count["saved"] else "NO",
                         *(count[k] for k in ("tried", "saved", "applied", "refused", "asked_consent", "undone", "fail")),
                         count["crash"] + count["harness_error"], failing, unsure])
    report.update(documents_total=len(docs), documents_with_a_saved_edit=sum(r[1] == "yes" for r in rows),
                  totals=totals, check_totals=check_totals, unconfirmed=unconfirmed,
                  content_order={k: len(v) for k, v in orders.items()})
    (out / "report.json").write_text(json.dumps(report, indent=1, ensure_ascii=False))

    md = ["# Corpus edit run", "", f"Commit `{meta['commit']}`, binary `{meta['binary_md5']}`, seed {meta['seed']}, "
          f"{meta['lines_per_page']} lines per page, {meta['minutes']:.0f} min.",
          "", f"Documents: {len(docs)}, with at least one saved edit: {report['documents_with_a_saved_edit']}.", "", f"Saved edits flagged `unconfirmed`: {dict(unconfirmed)}", "", "## Totals"]
    md += table(["outcome", "edits"], totals.most_common())
    md += table(["check", "pass", "fail", "inconclusive"],
                [[k, v["pass"], v["fail"], v["inconclusive"]] for k, v in sorted(check_totals.items())])
    md += ["", "Saved edits whose plain text broke because content jumps back along the line: "
           f"{ {k: len(v) for k, v in orders.items()} }", "", "## Documents", "", "`saved`: status 0. `applied`: saved and no check failed."]
    md += table(["document", "edited", "tried", "saved", "applied", "refused", "asked consent", "undone", "failed",
                 "crash", "checks failing", "inconclusive"], rows)
    md += ["", "## Refusals"] + table(["kind", "reason", "edits"], [[*k, n] for k, n in refusals.most_common()])
    md += ["", "## Undone by the engine's own check", ""]
    md += [f"- **{why}** ({sum(c.values())}): {dict(c)}"
           for why, c in sorted(undone.items(), key=lambda kv: -sum(kv[1].values()))]
    (out / "summary.md").write_text("\n".join(md + ["", "## Failures", ""] + failures) + "\n")
    print(json.dumps(totals))
    print(json.dumps(check_totals))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    scratch = Path(tempfile.gettempdir()) / "quire-corpus"
    for flag, options in (
            ("--quire", {"default": str(ROOT / "core" / "build" / "quire"), "help": "the engine's command-line tool"}),
            ("--docs", {"nargs": "*"}), ("--jobs", {"type": int, "default": 3}),
            ("--lines", {"type": int, "default": 6, "help": "editable lines tried on each sampled page"}),
            ("--seed", {"type": int, "default": 1}), ("--resume", {"action": "store_true"}),
            ("--no-chrome", {"action": "store_true"}), ("--styles", {"action": "store_true"}), ("--chromium", {"default": find_chromium()}),
            ("--work", {"default": str(scratch / "work")}), ("--out", {"default": str(scratch / "out")}),
            ("--results", {"default": str(scratch / "results")}), ("--fonts", {"default": str(scratch / "fonts")}),
            ("--system-fonts", {"default": "/usr/share/fonts"})):
        ap.add_argument(flag, **options)
    args = ap.parse_args()
    cfg = {"quire": args.quire, "seed": args.seed, "lines": args.lines, "work": Path(args.work), "qa": Path(args.out),
           "results": args.results, "fonts": args.fonts, "system_fonts": args.system_fonts, "chromium": args.chromium, "styles": args.styles}
    for folder in (cfg["work"] / "results", cfg["work"] / "chrome", cfg["qa"] / "samples", cfg["qa"] / "odd"):
        folder.mkdir(parents=True, exist_ok=True)
    configure(args.fonts, args.system_fonts)
    failed = [] if args.styles else fetch()
    manifest = json.loads((ROOT / "corpus" / "manifest.json").read_text())
    missing = [e["id"] for e in manifest if not (FILES / (e["id"] + ".pdf")).exists()]
    if missing:
        sys.exit(f"missing corpus files: {missing}")
    git = lambda *a: subprocess.run(["git", "-C", str(ROOT), *a], capture_output=True, text=True).stdout.strip()
    meta = {"binary_md5": hashlib.md5(Path(args.quire).read_bytes()).hexdigest()[:12], "seed": args.seed,
            "commit": git("log", "-1", "--format=%h %s"), "lines_per_page": args.lines,
            "engine_sources_modified": git("status", "--porcelain", "core/src", "core/include", "core/tools"),
            "font_downloads_failed": failed}
    started = time.time()
    docs, todo = [], []
    for e in manifest:
        if args.docs and e["id"] not in args.docs:
            continue
        done = cfg["work"] / "results" / (e["id"] + ".json")
        if args.resume and done.exists():
            docs.append(json.loads(done.read_text()))
        else:
            todo.append(e)
    # Largest first, so that the workers finish together.
    todo.sort(key=lambda e: -(e["bytes"] + 60000 * min(e["pages"], 8)))
    with ProcessPoolExecutor(max_workers=max(1, min(args.jobs, 3)), initializer=os.nice, initargs=(10,)) as pool:
        jobs = {pool.submit(run_doc, cfg, e): e["id"] for e in todo}
        for n, job in enumerate(as_completed(jobs), 1):
            try:
                info = job.result()
            except Exception:
                run = DocumentRun(cfg, {"id": jobs[job]})
                info = {"id": jobs[job], "pages": 0, "records": [run.record(
                    "document", 0, "document", "harness_error", message=traceback.format_exc()[-800:])]}
            docs.append(info)
            print(f"[{n}/{len(todo)}] {info['id']} {dict(Counter(r['verdict'] for r in info['records']))} "
                  f"{info.get('seconds')}s", flush=True)
    if not args.no_chrome:
        run_chrome(cfg, docs)
    meta["minutes"] = (time.time() - started) / 60
    summarise(cfg, docs, meta)


if __name__ == "__main__":
    main()
