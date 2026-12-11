#!/usr/bin/env python3
"""Build ringstore and run its tests, as CI does; the verdict comes from the
JUnit XML files the tests write, read with an XML parser.

    python3 -I tools/ci.py [--install-nim DIR] [--nim-bearssl DIR]

--install-nim DIR  download Nim NIM_VERSION into DIR (checked against its
                   SHA-256 below) and use it; without it `nim` from PATH.
--nim-bearssl DIR  a checkout of nim-bearssl to build with; without it the
                   commit pinned in ringstore.nimble is fetched, with its
                   BearSSL submodule, into build/deps/nim-bearssl.

Every tests/t_*.nim is built and run. A test program fails when it does not
build, when it exits with a status other than 0, when its build/<name>.xml is missing or not
well-formed, when it holds no test case, or when a case failed, had an
error or was skipped. Exit status 0 only when every program passed.
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

NIM_VERSION = "2.4.0"
NIM_SHA256 = "23c1c83d9031c498a2b3ad0bce153b8905710d04eb5922cf8ebd8f9d12125743"
NIM_URL = f"https://nim-lang.org/download/nim-{NIM_VERSION}-linux_x64.tar.xz"
BEARSSL_REPO = "https://github.com/zystem/nim-bearssl"
TEST_TIMEOUT = 600          # seconds per test program

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"


def run(cmd, **kw):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run(cmd, check=True, **kw)


def install_nim(dest: Path) -> Path:
    nim = dest / f"nim-{NIM_VERSION}" / "bin" / "nim"
    if nim.exists():
        return nim
    dest.mkdir(parents=True, exist_ok=True)
    archive = dest / f"nim-{NIM_VERSION}.tar.xz"
    print("+ download", NIM_URL, flush=True)
    # the site answers 403 to Python's default User-Agent
    req = urllib.request.Request(NIM_URL, headers={"User-Agent": "ringstore-ci"})
    with urllib.request.urlopen(req, timeout=120) as r, open(archive, "wb") as f:
        shutil.copyfileobj(r, f)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if digest != NIM_SHA256:
        sys.exit(f"ci: {NIM_URL}: SHA-256 {digest}, expected {NIM_SHA256}")
    with tarfile.open(archive) as t:
        t.extractall(dest, filter="data")
    archive.unlink()
    if not nim.exists():
        sys.exit(f"ci: {nim} not found in the archive")
    return nim


def pinned_bearssl() -> str:
    text = (ROOT / "ringstore.nimble").read_text()
    m = re.search(r"nim-bearssl#([0-9a-f]{40})", text)
    if not m:
        sys.exit("ci: no pinned nim-bearssl commit in ringstore.nimble")
    return m.group(1)


def fetch_bearssl(dest: Path) -> Path:
    commit = pinned_bearssl()
    if (dest / ".git").exists():
        head = subprocess.run(["git", "-C", dest, "rev-parse", "HEAD"],
                              capture_output=True, text=True).stdout.strip()
        if head == commit:
            return dest
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    run(["git", "-C", dest, "init", "-q"])
    run(["git", "-C", dest, "fetch", "-q", "--depth", "1", BEARSSL_REPO, commit])
    run(["git", "-C", dest, "checkout", "-q", "FETCH_HEAD"])
    run(["git", "-C", dest, "submodule", "update", "-q", "--init", "--depth", "1"])
    return dest


def check_xml(path: Path) -> list[str]:
    """Problems found in one JUnit file; empty when it passed."""
    if not path.exists():
        return [f"{path.name} is missing"]
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as e:
        return [f"{path.name} is not well-formed: {e}"]
    cases = list(root.iter("testcase"))
    if not cases:
        return [f"{path.name} holds no test case"]
    problems = []
    for c in cases:
        for child in c:
            if child.tag in ("failure", "error", "skipped"):
                msg = (child.get("message") or child.text or "").strip().splitlines()
                problems.append(f"{c.get('name')}: {child.tag}: {msg[0] if msg else ''}")
    print(f"ci: {path.name}: {len(cases)} cases, {len(problems)} not passed", flush=True)
    return problems


# Warnings that are errors, and the style check (docs/security-policies.md). A change that adds one of
# them does not build.
STRICT_WARNINGS = (
    "Deprecated ConfigDeprecated UnusedImport XIsNeverRead XmightNotBeenInit UnreachableCode UnreachableElse "
    "ResultShadowed ObservableStores UnsafeDefault UnsafeSetLen CaseTransition EachIdentIsTuple CastSizes "
    "CstringConv PtrToCstringConv ImplicitRangeConversion UnnamedBreak ImplicitDefaultValue "
    "InheritFromException GcUnsafe Uninit ProveInit StmtListLambda BareExcept UnsafeCode "
    "IgnoredSymbolInjection StdPrefix").split()


def strict_flags() -> list:
    return ["--styleCheck:error"] + [f"--warningAsError:{n}:on" for n in STRICT_WARNINGS]


def env_flags(env) -> list:
    """The C compiler and the flags of the environment, as the build honours them: CC (the compiler and the
    linker), CFLAGS (the compiler), LDFLAGS (the linker); what is not set is left to Nim's defaults."""
    flags = []
    if env.get("CC"):
        flags += [f"--gcc.exe:{env['CC']}", f"--gcc.linkerexe:{env['CC']}"]
    if env.get("CFLAGS"):
        flags.append(f"--passC:{env['CFLAGS']}")
    if env.get("LDFLAGS"):
        flags.append(f"--passL:{env['LDFLAGS']}")
    return flags


ASAN_FLAGS = ["-d:useMalloc", "--mm:orc",
              "--passC:-fsanitize=address,undefined -fno-omit-frame-pointer -g",
              "--passL:-fsanitize=address,undefined"]
ASAN_ENV = {"ASAN_OPTIONS": "detect_leaks=1", "UBSAN_OPTIONS": "halt_on_error=1:print_stacktrace=1"}
MMAP_RND = Path("/proc/sys/vm/mmap_rnd_bits")


def check_mmap_rnd() -> None:
    """An ASan binary built with an old libasan crashes at start now and then, with AddressSanitizer:DEADLYSIGNAL,
    when vm.mmap_rnd_bits is above 28. Stop when it is; say so when it cannot be read (it may be readable by root
    only). A crashed start is a failure of the run here, never a result and never counted as a pass."""
    try:
        bits = int(MMAP_RND.read_text())
    except (OSError, ValueError):
        print("ci: vm.mmap_rnd_bits cannot be read here: NOT checked; a start that crashes with DEADLYSIGNAL "
              "is reported as a failure", flush=True)
        return
    if bits > 28:
        sys.exit(f"ci: vm.mmap_rnd_bits is {bits}, above 28: an ASan binary can crash at start. "
                 "As root: sysctl vm.mmap_rnd_bits=28 (a kernel setting, done by the owner)")
    print(f"ci: vm.mmap_rnd_bits is {bits}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--install-nim", type=Path)
    ap.add_argument("--nim-bearssl", type=Path)
    ap.add_argument("--asan", action="store_true",
                    help="build the tests with AddressSanitizer, UndefinedBehaviorSanitizer and LeakSanitizer "
                         "(leaks are errors) and run them; the binary is not built")
    ap.add_argument("--musl", action="store_true",
                    help="build the binary and the tests static against musl (tools/static.py)")
    a = ap.parse_args()

    BUILD.mkdir(exist_ok=True)
    nim = str(install_nim(a.install_nim.resolve())) if a.install_nim else "nim"
    bearssl = (a.nim_bearssl.resolve() if a.nim_bearssl
               else fetch_bearssl(BUILD / "deps" / "nim-bearssl"))
    common = [nim, "c", "--hints:off", f"--path:{ROOT / 'src'}", f"--path:{bearssl}",
              *strict_flags(), *env_flags(os.environ)]
    if a.musl:
        sys.path.insert(0, str(ROOT / "tools"))   # python -I does not add it
        import static
        common += static.nim_flags(static.build_zstd(BUILD / "musl"))
        print("ci: building static against musl", flush=True)
    run([nim, "--version"])

    if a.asan:
        if a.musl:
            sys.exit("ci: --asan and --musl do not go together (the sanitizers need glibc)")
        check_mmap_rnd()
        common += ASAN_FLAGS
    else:
        # the binary, as it is measured
        run(common + ["-d:release", "--mm:orc", "-d:useMalloc",
                      f"-o:{BUILD / ('ringstore-musl' if a.musl else 'ringstore')}", ROOT / "src" / "ringstore.nim"],
            cwd=ROOT)

    failed = {}
    tests = sorted((ROOT / "tests").glob("t_*.nim"))
    if not tests:
        sys.exit("ci: no tests/t_*.nim")
    for t in tests:
        name = t.stem
        exe = BUILD / (f"asan_{name}" if a.asan else name)
        xml = BUILD / f"{name}.xml"
        xml.unlink(missing_ok=True)
        try:
            run(common + [f"-o:{exe}", t], cwd=ROOT)
        except subprocess.CalledProcessError:
            failed[name] = ["build failed"]
            continue
        print("+", exe, flush=True)
        try:
            status = subprocess.run([exe], cwd=ROOT, timeout=TEST_TIMEOUT,
                                    env={**os.environ, **(ASAN_ENV if a.asan else {})}).returncode
        except subprocess.TimeoutExpired:
            status = None
        problems = check_xml(xml)
        if status != 0:
            problems.insert(0, "timed out" if status is None else f"exit status {status}")
        if problems:
            failed[name] = problems

    print()
    for name, problems in failed.items():
        for p in problems:
            print(f"ci: FAIL {name}: {p}")
    print(f"ci: {len(tests) - len(failed)} of {len(tests)} test programs passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
