#!/usr/bin/env python3
"""Build ringstore and run its tests, as CI does; the verdict comes from the
JUnit XML files the tests write, read with an XML parser.

    python3 -I tools/ci.py [--install-nim DIR] [--nim-bearssl DIR]

--install-nim DIR  take Nim NIM_VERSION into DIR from the .deb of the nim-pkg release NIM_RELEASE
                   (checked against the SHA-256 below, and against its attestation when `gh` is
                   logged in) and use it; without it `nim` from PATH.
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
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

# Nim comes only from zystem/nim-pkg (the rule of 2026-12-31): the .deb of a release, pinned by its tag and
# by the SHA-256 of SHA256SUMS of that release; /opt/nim of the package is taken out, nothing is installed.
NIM_VERSION = "2.4.2"
NIM_RELEASE = "nim-2.4.2-r4"
NIM_DEB = "nim_2.4.2-4_amd64.deb"
NIM_DEB_SHA256 = "4d7cbb935c1ac4d58b256b976d3631062081e386c83c358294cc77eaaebae58a"
NIM_REPO = "zystem/nim-pkg"
NIM_URL = f"https://github.com/{NIM_REPO}/releases/download/{NIM_RELEASE}/{NIM_DEB}"
BEARSSL_REPO = "https://github.com/zystem/nim-bearssl"
TEST_TIMEOUT = 600          # seconds per test program

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"


def run(cmd, **kw):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run(cmd, check=True, **kw)


def download(url: str, out: Path, sha256: str) -> None:
    """GET `url` into the file `out`; the body is checked against `sha256` (hex) and the file is removed
    when it differs."""
    req = urllib.request.Request(url, headers={"User-Agent": "ringstore-ci"})
    h = hashlib.sha256()
    with urllib.request.urlopen(req, timeout=120) as r, open(out, "wb") as f:
        while block := r.read(1 << 20):
            h.update(block)
            f.write(block)
    if h.hexdigest() != sha256:
        out.unlink()
        sys.exit(f"ci: {url}: SHA-256 {h.hexdigest()}, expected {sha256}")


def verify_attestation(deb: Path) -> None:
    """`gh attestation verify` of the package against the repository that built it. It needs `gh` and a
    login (GH_TOKEN, GITHUB_TOKEN or `gh auth login`); without them only the pinned SHA-256 is checked,
    and the run says so. A login that is there and a check that fails stop the run."""
    gh = shutil.which("gh")
    if gh is None:
        print(f"ci: attestation of {deb.name} not checked: `gh` is not installed "
              "(only the SHA-256 pinned in tools/ci.py was checked)", flush=True)
        return
    logged_in = bool(os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")) or subprocess.run(
        [gh, "auth", "status"], capture_output=True).returncode == 0
    if not logged_in:
        print(f"ci: attestation of {deb.name} not checked: `gh` has no login "
              "(only the SHA-256 pinned in tools/ci.py was checked)", flush=True)
        return
    run([gh, "attestation", "verify", str(deb), "--repo", NIM_REPO])


def deb_member(deb: Path, prefix: str) -> tuple[int, int, str]:
    """(offset, size, name) of the first member of the ar archive `deb` whose name starts with `prefix`."""
    with open(deb, "rb") as f:
        if f.read(8) != b"!<arch>\n":
            sys.exit(f"ci: {deb.name} is not an ar archive")
        while header := f.read(60):
            if len(header) != 60 or header[58:60] != b"`\n":
                sys.exit(f"ci: {deb.name}: a broken ar header")
            name = header[0:16].decode("ascii").strip().rstrip("/")
            size = int(header[48:58].decode("ascii").strip())
            if name.startswith(prefix):
                return f.tell(), size, name
            f.seek(size + size % 2, 1)
    raise SystemExit(f"ci: {deb.name} has no member {prefix}*")


def install_nim(dest: Path) -> Path:
    """Nim NIM_VERSION into dest/nim-<version>, from the .deb of the nim-pkg release NIM_RELEASE (its SHA-256
    is pinned above, its attestation is checked when `gh` is logged in; only /opt/nim is taken out, with the
    `data` filter of tarfile)."""
    nim = dest / f"nim-{NIM_VERSION}" / "bin" / "nim"
    if nim.exists():
        return nim
    dest.mkdir(parents=True, exist_ok=True)
    print(f"+ get {NIM_URL} (Nim {NIM_VERSION})", flush=True)
    stage = Path(tempfile.mkdtemp(prefix="nim-", dir=dest))
    try:
        deb = stage / NIM_DEB
        download(NIM_URL, deb, NIM_DEB_SHA256)
        verify_attestation(deb)
        offset, size, name = deb_member(deb, "data.tar")
        if not name.endswith((".gz", ".xz")):
            sys.exit(f"ci: {NIM_DEB}: the data member is {name}, expected .gz or .xz")
        with open(deb, "rb") as f:
            f.seek(offset)
            data = io.BytesIO(f.read(size))
        with tarfile.open(fileobj=data) as t:
            members = []
            for m in t.getmembers():
                m.name = m.name.removeprefix("./")
                if m.name == "opt/nim" or m.name.startswith("opt/nim/"):
                    members.append(m)
            t.extractall(stage / "root", members=members, filter="data")
        src = stage / "root" / "opt" / "nim"
        if not (src / "bin" / "nim").exists():
            sys.exit(f"ci: /opt/nim/bin/nim not found in {NIM_DEB}")
        shutil.move(str(src), str(dest / f"nim-{NIM_VERSION}"))
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    if not nim.exists():
        sys.exit(f"ci: {nim} not found after the unpack")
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
