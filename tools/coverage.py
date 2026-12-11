#!/usr/bin/env python3
"""Statement coverage of src/ by the test programs, measured with gcov on the C the Nim compiler writes (its `#line`
directives map every line back to the .nim file).

    python3 -I tools/coverage.py [--min 80] [--nim PATH] [--nim-bearssl DIR]

Each tests/t_*.nim is built with `--coverage`, run, and read with `gcov --json-format`; the program src/ringstore.nim
is built too and started twice (its usage text and `dump` of an empty directory), so that its lines are counted
(they are mostly not run by the tests). A line of src/ counts as covered when any program ran it. The
percentage is covered lines of all executable lines of src/*.nim and src/ringstore/*.nim (the C files are not
counted). Writes build/coverage.json and build/coverage.xml (JUnit: one case, "statement coverage is at least
MIN"; the exit code and the XML are the verdict). Needs gcc and gcov.
"""
import argparse
import gzip
import json
import os
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
sys.path.insert(0, str(ROOT / "tools"))
import ci  # noqa: E402


def run(cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, **kw)
    return r


def build_and_run(nim, bearssl, source, name, args):
    cache = BUILD / "cov" / name
    shutil.rmtree(cache, ignore_errors=True)
    exe = BUILD / "cov" / f"{name}.bin"
    r = run([nim, "c", "--hints:off", f"--path:{ROOT / 'src'}", f"--path:{bearssl}", "-d:useMalloc", "--mm:orc",
             "--lineDir:on", f"--nimcache:{cache}", "--passC:--coverage", "--passL:--coverage", f"-o:{exe}", source],
            cwd=ROOT)
    if r.returncode:
        sys.exit(f"coverage: {source} did not build:\n{r.stdout}{r.stderr}")
    for a in args:
        r = run([exe, *a], cwd=ROOT)
        if name.startswith("t_") and r.returncode != 0:
            sys.exit(f"coverage: {name} failed (status {r.returncode}); a coverage of failing tests is not taken:\n"
                     f"{r.stdout[-800:]}{r.stderr[-800:]}")
    return cache


def read_gcov(cache, lines):
    """Add the executable lines of src/ and their counts from the .gcda files of one program to `lines`."""
    for gcda in sorted(cache.glob("*.gcda")):
        with tempfile.TemporaryDirectory() as d:
            r = run(["gcov", "--json-format", "--branch-probabilities", "-o", cache, gcda], cwd=d)
            if r.returncode:
                sys.exit(f"coverage: gcov {gcda.name}: {r.stderr}")
            for j in Path(d).glob("*.gcov.json.gz"):
                doc = json.loads(gzip.open(j).read())
                for f in doc["files"]:
                    path = (Path(doc["current_working_directory"]) / f["file"]).resolve()
                    try:
                        rel = path.relative_to(ROOT / "src")
                    except ValueError:
                        continue
                    if path.suffix != ".nim":
                        continue
                    for ln in f["lines"]:
                        key = (str(rel), ln["line_number"])
                        lines[key] = lines.get(key, 0) + ln["count"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--min", type=float, default=80.0)
    ap.add_argument("--nim", default=None)
    ap.add_argument("--install-nim", type=Path, default=None,
                    help="download the pinned Nim into DIR (checked against its SHA-256) and use it")
    ap.add_argument("--nim-bearssl", type=Path, default=None)
    a = ap.parse_args()
    BUILD.mkdir(exist_ok=True)
    nim = (str(ci.install_nim(a.install_nim.resolve())) if a.install_nim else
           a.nim or (str(p) if (p := next((BUILD / "nim").glob("nim-*/bin/nim"), None)) else "nim"))
    (BUILD / "cov").mkdir(parents=True, exist_ok=True)
    empty = BUILD / "cov" / "empty-data"
    empty.mkdir(exist_ok=True)
    lines = {}
    programs = [(ROOT / "src" / "ringstore.nim", "ringstore", [[], ["dump", f"--data={empty}"]])]
    programs += [(t, t.stem, [[]]) for t in sorted((ROOT / "tests").glob("t_*.nim"))]
    for source, name, runs in programs:
        print(f"coverage: {name}", flush=True)
        read_gcov(build_and_run(nim, (a.nim_bearssl.resolve() if a.nim_bearssl else ci.fetch_bearssl(BUILD / "deps" / "nim-bearssl")), source, name, runs), lines)
    per = {}
    for (f, _), c in lines.items():
        t = per.setdefault(f, [0, 0])
        t[1] += 1
        t[0] += 1 if c > 0 else 0
    total = [sum(v[0] for v in per.values()), sum(v[1] for v in per.values())]
    pct = 100.0 * total[0] / total[1] if total[1] else 0.0
    for f, (c, n) in sorted(per.items()):
        print(f"  {f:32} {c:5}/{n:<5} {100.0 * c / n:6.1f}%")
    print(f"coverage: statement coverage {pct:.1f}% ({total[0]} of {total[1]} lines), minimum {a.min}%")
    (BUILD / "coverage.json").write_text(json.dumps(
        {"percent": round(pct, 2), "covered": total[0], "lines": total[1],
         "files": {f: {"covered": c, "lines": n} for f, (c, n) in sorted(per.items())}}, indent=2) + "\n")
    suite = ET.Element("testsuite", name="coverage", tests="1", failures="0" if pct >= a.min else "1")
    tc = ET.SubElement(suite, "testcase", name=f"statement coverage is at least {a.min}% (is {pct:.1f}%)")
    if pct < a.min:
        ET.SubElement(tc, "failure", message=f"{pct:.1f}% < {a.min}%")
    root = ET.Element("testsuites")
    root.append(suite)
    ET.ElementTree(root).write(BUILD / "coverage.xml", encoding="utf-8", xml_declaration=True)
    got = ET.parse(BUILD / "coverage.xml").getroot().find("testsuite")
    bad = [t for t in got.iter("testcase") if t.find("failure") is not None]
    sys.exit(1 if bad or pct < a.min else 0)


if __name__ == "__main__":
    main()
