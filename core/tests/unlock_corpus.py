#!/usr/bin/env python3
"""Encrypts public documents with other programs, unlocks them with Quire and
checks the copies with readers that share no code with it.

usage: unlock_corpus.py QUIRE CORPUS_DIR WORK_DIR [ID...]

Needs qpdf, mutool and poppler. pypdf and pyhanko add more encryption programs.
Prints one line per file and writes WORK_DIR/results.json.
"""
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

USER, OWNER = "open sesame", "0wner-Secret"
PAGES_DRAWN = 3


def run(args, stdin=None, timeout=900):
    return subprocess.run([str(a) for a in args], input=stdin, capture_output=True, timeout=timeout)


def by_qpdf(*options):
    def encrypt(src, dst, user, owner):
        r = run(["qpdf", "--allow-weak-crypto", "--encrypt", user, owner, *options, "--", src, dst])
        return r.returncode in (0, 3)
    return encrypt


def by_mutool(method):
    def encrypt(src, dst, user, owner):
        args = ["mutool", "clean", "-E", method, "-O", owner, "-P", "-1340"]
        return run(args + (["-U", user] if user else []) + [src, dst]).returncode == 0
    return encrypt


def by_pypdf(algorithm):
    def encrypt(src, dst, user, owner):
        import pypdf
        w = pypdf.PdfWriter(clone_from=str(src))
        w.encrypt(user, owner, algorithm=algorithm)
        w.write(str(dst))
        return True
    return encrypt


ENCRYPTERS = {
    "qpdf rc4-40": (by_qpdf("40"), "rc4", 40, 2),
    "qpdf rc4-128": (by_qpdf("128", "--use-aes=n"), "rc4", 128, 3),
    "qpdf aes-128": (by_qpdf("128", "--use-aes=y"), "aes", 128, 4),
    "qpdf aes-128 clear metadata": (by_qpdf("128", "--use-aes=y", "--cleartext-metadata"), "aes", 128, 4),
    "qpdf aes-256 r5": (by_qpdf("256", "--force-R5"), "aes", 256, 5),
    "qpdf aes-256 r6": (by_qpdf("256"), "aes", 256, 6),
    "qpdf aes-256 r6 clear metadata": (by_qpdf("256", "--cleartext-metadata"), "aes", 256, 6),
    "mutool rc4-40": (by_mutool("rc4-40"), "rc4", 40, 2),
    "mutool rc4-128": (by_mutool("rc4-128"), "rc4", 128, 3),
    "mutool aes-128": (by_mutool("aes-128"), "aes", 128, 4),
    "mutool aes-256": (by_mutool("aes-256"), "aes", 256, 6),
}
try:
    import pypdf  # noqa: F401
    for name, cipher, bits, revision in (("RC4-128", "rc4", 128, 3), ("AES-128", "aes", 128, 4),
                                         ("AES-256-R5", "aes", 256, 5), ("AES-256", "aes", 256, 6)):
        ENCRYPTERS["pypdf " + name.lower()] = (by_pypdf(name), cipher, bits, revision)
except ImportError:
    pass


def digest(data):
    return hashlib.sha256(data).hexdigest()


def view(path, work, password=None):
    """What independent readers make of a file. The password is only for test files."""
    out = {}
    info = run(["pdfinfo", *(["-upw", password] if password else []), path])
    fields = dict(line.split(":", 1) for line in info.stdout.decode("utf-8", "replace").splitlines() if ":" in line)
    pages = int(fields.get("Pages", "0"))
    out["info"] = {k: fields.get(k, "").strip() for k in ("Title", "Author", "Creator", "Form", "Tagged", "Pages", "Page size")}
    out["encrypted"] = fields.get("Encrypted", "?").strip().split(" ")[0]
    pw = ["-upw", password] if password else []
    out["poppler text"] = digest(run(["pdftotext", "-layout", *pw, path, "-"]).stdout)
    out["poppler links"] = digest(run(["pdfinfo", "-url", *pw, path]).stdout)
    out["poppler outline and destinations"] = digest(run(["pdfinfo", "-dests", *pw, path]).stdout)
    out["poppler metadata"] = digest(run(["pdfinfo", "-meta", *pw, path]).stdout)
    # Object numbers change, and so does the packed size: encryption adds padding.
    images = run(["pdfimages", "-list", *pw, path]).stdout.decode("utf-8", "replace").splitlines()[2:]
    out["poppler images"] = digest("\n".join(" ".join(r[:59].split()) for r in images).encode())
    fonts = run(["pdffonts", *pw, path]).stdout.decode("utf-8", "replace").splitlines()[2:]
    out["poppler fonts"] = digest("\n".join(sorted(r[:-10].rstrip() for r in fonts)).encode())
    out["poppler image data"] = extracted(["pdfimages", "-all", "-l", "3", *pw, path], work)
    out["poppler attachment data"] = extracted(["pdfdetach", "-saveall", *pw, path, "-o"], work)
    out["poppler attachments"] = run(["pdfdetach", "-list", *pw, path]).stdout.decode("utf-8", "replace")
    drawn = sorted({1, (pages + 1) // 2, pages})[:PAGES_DRAWN]
    mpw = ["-p", password] if password else []
    for p in drawn:
        out[f"poppler page {p}"] = digest(run(["pdftoppm", "-r", "60", "-f", p, "-l", p, *pw, path]).stdout)
        out[f"mutool page {p}"] = digest(run(["mutool", "draw", "-q", *mpw, "-r", "60", "-F", "ppm", "-o", "-", path, p]).stdout)
    out["mutool text"] = digest(run(["mutool", "draw", "-q", *mpw, "-F", "txt", "-o", "-", path]).stdout)
    out["mutool outline"] = digest(run(["mutool", "show", *mpw, path, "outline"]).stdout)
    return out


def extracted(args, work):
    folder = work / "extracted"
    folder.mkdir()
    run([*args, folder / "x" if args[0] == "pdfimages" else folder])
    out = digest(repr([(p.name, digest(p.read_bytes())) for p in sorted(folder.iterdir())]).encode())
    shutil.rmtree(folder)
    return out


def quire(tool, *args, stdin=None):
    r = run([tool, *args], stdin=stdin)
    try:
        return json.loads(r.stdout.decode("utf-8", "replace"), strict=False)
    except ValueError:
        return {"status": "crashed", "message": r.stderr.decode("utf-8", "replace")[-300:], "code": r.returncode}


def first_edit(tool, path, out):
    """Shortens the first editable line of some length by its last letter."""
    for page in range(3):
        for line in quire(tool, "lines", path, page).get("lines", []):
            if line["editable"] and len(line["text"]) > 8 and line["text"][-1].isalnum():
                out.unlink(missing_ok=True)
                r = quire(tool, "edit", path, page, line["line"], line["text"][:-1], out, "--allow", "signature")
                return {"status": r["status"], "message": r["message"], "line": line["text"]}
    return None


def main():
    tool, corpus, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2]), Path(sys.argv[3])
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    files = sorted(corpus.glob("*.pdf"))
    if len(sys.argv) > 4:
        files = [f for f in files if f.stem in sys.argv[4:]]
    names, results, bad = list(ENCRYPTERS), [], 0
    turn = 0
    for f in files:
        state = quire(tool, "protection", f)
        row = {"id": f.stem, "state": state.get("state"), "problems": []}
        results.append(row)
        locked, copy = work / "locked.pdf", work / "copy.pdf"
        if state.get("state") == "restricted":
            # These came encrypted, and nobody gave us their owner passwords.
            for password, want in (("", "needs_owner_password"), ("wrong", "wrong_password")):
                r = quire(tool, "unlock", f, copy, stdin=password.encode() + b"\n")
                if r["status"] != want or copy.exists():
                    row["problems"].append(f"{want} expected, got {r['status']}")
        elif state.get("state") != "none":
            row["problems"].append("unexpected state")
        else:
            name = names[turn % len(names)]
            kind = ("both, open", "both, owner", "owner only")[turn // len(names) % 3]
            turn += 1
            row["encrypted_by"], row["kind"] = name, kind
            encrypt, cipher, bits, revision = ENCRYPTERS[name]
            locked.unlink(missing_ok=True)
            user = "" if kind == "owner only" else USER
            try:
                done = encrypt(f, locked, user, OWNER) and locked.exists()
            except Exception as e:  # the other program's failure, not ours
                done = False
                row["encrypter_error"] = repr(e)[:200]
            if not done:
                row["skipped"] = "couldn't be encrypted"
                print(f"SKIP {f.stem}: {name}", flush=True)
                continue
            p = quire(tool, "protection", locked)
            want = ("password" if user else "restricted", cipher, bits, revision)
            if (p.get("state"), p.get("cipher"), p.get("key_bits"), p.get("revision")) != want:
                row["problems"].append(f"protection reported as {p}")
            before = digest(locked.read_bytes())
            r = quire(tool, "unlock", locked, copy, stdin=b"wrong\n")
            if r["status"] != "wrong_password" or copy.exists():
                row["problems"].append(f"wrong password gave {r['status']}")
            password = USER if kind == "both, open" else OWNER
            r = quire(tool, "unlock", locked, copy, stdin=password.encode() + b"\n")
            row["unlock"] = r
            if r["status"] != "ok":
                row["problems"].append(f"unlock gave {r['status']}: {r.get('message')}")
            else:
                if r["matched"] != ("open" if kind == "both, open" else "owner"):
                    row["problems"].append(f"matched {r['matched']}")
                if r["damaged"]:
                    row["problems"].append("reported as damaged")
                # Compared with the encrypted file, read with its password by the
                # same reader, so changes made by the encrypter don't count.
                a, b = view(locked, work, user or None), view(copy, work)
                if "clear metadata" in name:
                    # poppler decrypts such metadata although it isn't encrypted.
                    a["poppler metadata"] = digest(run(["pdfinfo", "-meta", f]).stdout)
                if b["encrypted"] != "no":
                    row["problems"].append("poppler says it is encrypted")
                row["readings"] = len(a) - 1
                row["problems"] += [f"{k} differs" for k in a if k != "encrypted" and a[k] != b.get(k)]
                if run(["qpdf", "--check", copy]).returncode and not run(["qpdf", "--check", f]).returncode:
                    row["problems"].append("qpdf --check complains")
                edited = work / "edited.pdf"
                row["edit"], row["edit_before"] = first_edit(tool, copy, edited), first_edit(tool, f, edited)
            if digest(locked.read_bytes()) != before:
                row["problems"].append("the original changed")
            copy.unlink(missing_ok=True)
        left = [x.name for x in work.iterdir() if x.name not in ("locked.pdf", "edited.pdf")]
        if left:
            row["problems"].append(f"left behind: {left}")
        bad += bool(row["problems"])
        print("FAIL" if row["problems"] else "ok  ", f.stem, row.get("encrypted_by", row["state"]), row.get("kind", ""),
              "; ".join(row["problems"]), flush=True)
    (work / "results.json").write_text(json.dumps(results, indent=1, ensure_ascii=False))
    edits = [r for r in results if r.get("edit")]
    print(f"{len(results)} files, {bad} with problems, {sum('skipped' in r for r in results)} skipped")
    print(f"edits after unlocking: {sum(r['edit']['status'] == 0 for r in edits)} of {len(edits)} saved; "
          f"same edit before encryption: {sum((r['edit_before'] or {}).get('status') == 0 for r in edits)}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
