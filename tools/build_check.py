#!/usr/bin/env python3
"""Checks the build flags of tools/ci.py (writes build/build_check.xml, JUnit; the exit code and the XML are the
verdict):

    python3 -I tools/build_check.py [--nim PATH | --install-nim DIR]

Cases: CC, CFLAGS and LDFLAGS of the environment reach the Nim command line; every warning named in
STRICT_WARNINGS is one the compiler knows (an unknown name is only a warning of its own, so the compiler is asked);
CFLAGS really reaches the C compiler (a program that needs a define from CFLAGS builds only with it).
"""
import argparse
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import ci  # noqa: E402

NIM = "nim"


def nim(*args, cwd=None):
    return subprocess.run([NIM, *args], capture_output=True, text=True, cwd=cwd)


def env_reaches_nim():
    got = ci.env_flags({"CC": "clang", "CFLAGS": "-O2 -g", "LDFLAGS": "-Wl,-z,relro"})
    assert got == ["--gcc.exe:clang", "--gcc.linkerexe:clang", "--passC:-O2 -g", "--passL:-Wl,-z,relro"], got
    assert ci.env_flags({}) == [], "nothing set must leave Nim's defaults"


def warning_names_are_known():
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "t.nim").write_text("echo 1\n")
        r = nim("c", "--hints:off", *ci.strict_flags(), f"--out:{d}/t", f"{d}/t.nim")
        assert r.returncode == 0, r.stdout + r.stderr
        assert "unknown warning" not in r.stdout + r.stderr, r.stdout + r.stderr


def cflags_reach_the_c_compiler():
    src = ('{.emit: "#ifndef FROM_CFLAGS\\n#error CFLAGS did not reach the C compiler\\n#endif".}\n'
           'echo "built"\n')
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "t.nim").write_text(src)
        without = nim("c", "--hints:off", f"--out:{d}/t", f"--nimcache:{d}/c1", f"{d}/t.nim")
        assert without.returncode != 0, "the program must not build without the define"
        flags = ci.env_flags({"CFLAGS": "-DFROM_CFLAGS"})
        with_ = nim("c", "--hints:off", *flags, f"--out:{d}/t", f"--nimcache:{d}/c2", f"{d}/t.nim")
        assert with_.returncode == 0, with_.stdout + with_.stderr


CASES = [env_reaches_nim, warning_names_are_known, cflags_reach_the_c_compiler]


def main():
    global NIM
    ap = argparse.ArgumentParser()
    ap.add_argument("--nim", default=None)
    ap.add_argument("--install-nim", type=Path, default=None,
                    help="take the pinned Nim into DIR (checked against its SHA-256) and use it")
    a = ap.parse_args()
    NIM = str(ci.install_nim(a.install_nim.resolve())) if a.install_nim else a.nim or (str(p) if (p := next((ROOT / "build" / "nim").glob("nim-*/bin/nim"), None)) else "nim")
    out = ROOT / "build" / "build_check.xml"
    out.parent.mkdir(exist_ok=True)
    suite = ET.Element("testsuite", name="build_check")
    failed = 0
    for case in CASES:
        t0 = time.time()
        tc = ET.SubElement(suite, "testcase", name=case.__name__.replace("_", " "))
        try:
            case()
        except Exception as e:
            failed += 1
            ET.SubElement(tc, "failure", message=f"{type(e).__name__}: {e}"[:500]).text = repr(e)
            print(f"FAIL {case.__name__}: {e}", file=sys.stderr)
        tc.set("time", f"{time.time() - t0:.3f}")
    suite.set("tests", str(len(CASES)))
    suite.set("failures", str(failed))
    root = ET.Element("testsuites")
    root.append(suite)
    ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
    got = ET.parse(out).getroot().find("testsuite")
    bad = [tc.get("name") for tc in got.iter("testcase") if tc.find("failure") is not None]
    print(f"build_check: {len(CASES)} cases, {len(bad)} not passed")
    sys.exit(1 if failed or bad else 0)


if __name__ == "__main__":
    main()
