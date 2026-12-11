#!/usr/bin/env python3
"""Builds the static binary twice, with different build directories and different times, and compares the bytes
(docs/security-policies.md: the release binary must be repeatable).

    python3 -I tools/repro_check.py [--nim PATH] [--nim-bearssl DIR]

Each build has its own nimcache and its own output path. What makes the bytes differ is a path or a time in the
file; the compiler is told to map the build directory away (-ffile-prefix-map) and the C files are built from the
same source. Writes build/repro_check.xml (JUnit; the exit code and the XML are the verdict). Needs musl-gcc.
"""
import argparse
import hashlib
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
sys.path.insert(0, str(ROOT / "tools"))
import ci  # noqa: E402
import static  # noqa: E402


def build(nim, bearssl, lib, cache, out):
    cmd = [nim, "c", "--hints:off", "-d:release", "--mm:orc", "-d:useMalloc", f"--path:{ROOT / 'src'}",
           f"--path:{bearssl}", f"--nimcache:{cache}", f"-o:{out}", *static.nim_flags(lib),
           f"--passC:-ffile-prefix-map={cache}=/build/cache -ffile-prefix-map={ROOT}=/build/src "
           f"-ffile-prefix-map={bearssl}=/build/bearssl", str(ROOT / "src" / "ringstore.nim")]
    r = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
    if r.returncode:
        sys.exit(f"repro: build failed:\n{r.stdout}{r.stderr}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--nim", default=None)
    ap.add_argument("--install-nim", type=Path, default=None,
                    help="download the pinned Nim into DIR (checked against its SHA-256) and use it")
    ap.add_argument("--nim-bearssl", type=Path, default=None)
    a = ap.parse_args()
    BUILD.mkdir(exist_ok=True)
    nim = (str(ci.install_nim(a.install_nim.resolve())) if a.install_nim else
           a.nim or (str(p) if (p := next((BUILD / "nim").glob("nim-*/bin/nim"), None)) else "nim"))
    bearssl = (a.nim_bearssl.resolve() if a.nim_bearssl else ci.fetch_bearssl(BUILD / "deps" / "nim-bearssl"))
    lib = static.build_zstd(BUILD / "musl")
    digests = []
    with tempfile.TemporaryDirectory() as d:
        for n in (1, 2):
            out = Path(d) / f"run{n}" / "ringstore"
            out.parent.mkdir()
            build(nim, bearssl, lib, Path(d) / f"cache{n}", out)
            digests.append(hashlib.sha256(out.read_bytes()).hexdigest())
            print(f"repro: build {n}: {digests[-1]}", flush=True)
            if n == 1:
                time.sleep(2)
    same = digests[0] == digests[1]
    suite = ET.Element("testsuite", name="repro_check", tests="1", failures="0" if same else "1")
    tc = ET.SubElement(suite, "testcase", name="two builds give the same bytes")
    if not same:
        ET.SubElement(tc, "failure", message=f"{digests[0]} != {digests[1]}")
    root = ET.Element("testsuites")
    root.append(suite)
    BUILD.mkdir(exist_ok=True)
    ET.ElementTree(root).write(BUILD / "repro_check.xml", encoding="utf-8", xml_declaration=True)
    got = ET.parse(BUILD / "repro_check.xml").getroot().find("testsuite")
    bad = [t for t in got.iter("testcase") if t.find("failure") is not None]
    print("repro: the two builds are", "identical" if same else "DIFFERENT")
    sys.exit(1 if bad or not same else 0)


if __name__ == "__main__":
    main()
