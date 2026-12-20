#!/usr/bin/env python3
"""Checks that the documents are true where a program can be asked. Writes build/docs_check.xml (JUnit);
the exit code is the verdict, and the XML is checked as well.

    python3 -I tools/docs_check.py [--demo]

Cases: every relative link of README.md and docs/*.md points at a file that exists; every page in docs/ is in
docs/README.md and says its kind; every `--option` named in the README or the docs is one that
src/ringstore.nim reads (or the other tools' own); with --demo the try-it of the README is run
(tools/demo.py) and the lines the README shows are compared with what it prints.
"""
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PAGES = [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]
LINK = re.compile(r"\]\(([^)#\s]+)(?:#[^)]*)?\)")
# options of other programs that the docs name
OTHER = {"install-nim", "nim-bearssl", "musl", "binary", "seconds", "corpus", "crashes", "cache", "junit", "bundle", "demo", "set", "context", "dry-run", "out",
         "log", "duration", "memory", "cpu-quota", "interval", "from-file", "namespace", "version", "wait",
         "timeout", "show-only", "kube-context", "create-namespace", "port", "address", "output", "all",
         "type", "name", "cert", "key", "subject", "option", "mm", "no-push", "dry-run", "style", "warning", "asan", "as", "group", "clusterrole", "reuse-values", "user", "min", "warningAsError"}


def links_exist():
    bad = []
    for page in PAGES:
        for target in LINK.findall(page.read_text()):
            if re.match(r"[a-z]+:", target):
                continue
            if not (page.parent / target).resolve().exists():
                bad.append(f"{page.relative_to(ROOT)} -> {target}")
    assert not bad, "links to files that do not exist: " + "; ".join(bad)


def index_lists_every_page():
    index = (ROOT / "docs" / "README.md").read_text()
    for page in sorted((ROOT / "docs").glob("*.md")):
        if page.name == "README.md":
            continue
        assert f"]({page.name})" in index, f"docs/README.md does not list {page.name}"
        head = "\n".join(page.read_text().splitlines()[:6])
        assert re.search(r"^Kind: ", head, re.M), f"{page.name} does not say its kind in the first lines"


def options_exist():
    source = (ROOT / "src" / "ringstore.nim").read_text()
    bad = []
    for page in PAGES:
        for name in set(re.findall(r"`--([a-z][a-z-]+)", page.read_text())):
            if name in OTHER or f'"{name}"' in source:
                continue
            bad.append(f"{page.relative_to(ROOT)}: --{name}")
    assert not bad, "options that ringstore.nim does not read: " + "; ".join(bad)


def demo_matches_readme():
    r = subprocess.run([sys.executable, "-I", str(ROOT / "tools" / "demo.py")],
                       capture_output=True, text=True, timeout=120)
    assert r.returncode == 0, r.stderr[-500:]
    shown = (ROOT / "README.md").read_text()
    for must in ["GET /readyz -> 200 ready", "GET /v1/series -> 200, 92 series", "exit status of ringstore: 0",
                 "stopped: series=0 added=", "write_errors=0"]:
        assert must in shown, f"the README does not show: {must}"
        assert must in r.stdout, f"the demo did not print: {must}\n{r.stdout[-800:]}"
    for want in ["errors=0", "late=0", "ready=true"]:
        assert want in r.stdout, f"the demo's stats lack {want}"


def main():
    cases = [links_exist, index_lists_every_page, options_exist]
    if "--demo" in sys.argv:
        cases.append(demo_matches_readme)
    out = ROOT / "build" / "docs_check.xml"
    out.parent.mkdir(exist_ok=True)
    suite = ET.Element("testsuite", name="docs_check")
    failed = 0
    for case in cases:
        t0 = time.time()
        tc = ET.SubElement(suite, "testcase", name=case.__name__.replace("_", " "))
        try:
            case()
        except Exception as e:
            failed += 1
            ET.SubElement(tc, "failure", message=f"{type(e).__name__}: {e}"[:500]).text = repr(e)
            print(f"FAIL {case.__name__}: {e}", file=sys.stderr)
        tc.set("time", f"{time.time() - t0:.3f}")
    suite.set("tests", str(len(cases)))
    suite.set("failures", str(failed))
    root = ET.Element("testsuites")
    root.append(suite)
    ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
    got = ET.parse(out).getroot().find("testsuite")
    bad = [tc.get("name") for tc in got.iter("testcase") if tc.find("failure") is not None]
    print(f"docs_check: {len(cases)} cases, {len(bad)} not passed")
    sys.exit(1 if failed or bad else 0)


if __name__ == "__main__":
    main()
