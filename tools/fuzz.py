#!/usr/bin/env python3
"""Builds the libFuzzer targets of fuzz/ and runs them (docs/fuzzing.md).

    python3 -I tools/fuzz.py build [--out DIR] [--nim PATH | --install-nim DIR]
    python3 -I tools/fuzz.py run NAME [--seconds N] [--out DIR]

build  one binary per target in DIR (default build/fuzz), with a seed corpus
       zip next to it (<name>_seed_corpus.zip, from tests/corpus/<dir>).
       Inside ClusterFuzzLite (.clusterfuzzlite/build.sh) the compiler and the
       flags come from its environment: CC, CFLAGS, LIB_FUZZING_ENGINE, OUT, WORK
       (libzstd.a and the Nim cache go to WORK, build/fuzz-work without it).
       Without them: clang, AddressSanitizer and UndefinedBehaviorSanitizer.
run    runs one built target on a copy of its corpus for N seconds (default
       60; 0 only replays the saved inputs) and writes build/fuzz_<name>.xml
       (JUnit). The exit status is the verdict; a crash input is kept in
       build/fuzz-crashes/ and must become a regression test.
"""

import argparse
import importlib.util
import os
import shlex
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path
from xml.sax.saxutils import quoteattr

ROOT = Path(__file__).resolve().parent.parent

# name -> (source, corpus folder under tests/corpus)
TARGETS = {
    "fuzz_codec": ("fuzz/fuzz_codec.nim", "codec"),
    "fuzz_kubelet": ("fuzz/fuzz_kubelet.nim", "kubelet"),
    "fuzz_selector": ("fuzz/fuzz_selector.nim", "selector"),
    "fuzz_route": ("fuzz/fuzz_route.nim", "route"),
    "fuzz_peer": ("fuzz/fuzz_peer.nim", "peer"),
}


def run(cmd, **kw):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run([str(c) for c in cmd], check=True, **kw)


def load_ci():
    """tools/ci.py holds the pinned Nim; -I keeps this folder off sys.path, so load it by path."""
    spec = importlib.util.spec_from_file_location("ringstore_ci", ROOT / "tools" / "ci.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def find_nim(args) -> str:
    if args.nim:
        return args.nim
    if args.install_nim:
        return str(load_ci().install_nim(Path(args.install_nim)))
    found = shutil.which("nim")
    if not found:
        sys.exit("fuzz: no nim on PATH (use --nim PATH or --install-nim DIR)")
    return found


def toolchain():
    """The compiler and the flags: ClusterFuzzLite's environment, or the local defaults."""
    cc = os.environ.get("CC") or "clang"
    cflags = shlex.split(os.environ.get("CFLAGS") or
                         "-O1 -g -fno-omit-frame-pointer -fsanitize=fuzzer-no-link "
                         "-fsanitize=address,undefined")
    engine = shlex.split(os.environ.get("LIB_FUZZING_ENGINE") or "-fsanitize=fuzzer")
    # the link line: every sanitizer of the compile line (not the fuzzer-no-link one) and the engine
    sanitizers = [f for f in cflags if f.startswith("-fsanitize") and "fuzzer-no-link" not in f]
    return cc, cflags, sanitizers + engine


def build_zstd(work: Path, cc: str, cflags: list) -> Path:
    """libzstd.a from the pinned source, with the same flags as the targets (it is linked in, no shared library)."""
    lib = work / "libzstd.a"
    run([sys.executable, "-I", ROOT / "tools" / "fetch_zstd.py"])
    zdir = ROOT / "build" / "deps" / "zstd" / "lib"
    objs = work / "zstd-obj"
    objs.mkdir(parents=True, exist_ok=True)
    made = []
    for sub in ("common", "compress", "decompress"):
        for c in sorted((zdir / sub).glob("*.c")):
            o = objs / f"{sub}_{c.stem}.o"
            # zstd wraps unsigned integers on purpose (0 - 1 for an unknown size); its own code only is not
            # checked for that, ours is (docs/fuzzing.md)
            run([cc, *cflags, "-fno-sanitize=unsigned-integer-overflow", "-DZSTD_DISABLE_ASM", "-DZSTD_MULTITHREAD=0", "-I", zdir,
                 "-I", zdir / "common", "-c", "-o", o, c])
            made.append(o)
    lib.unlink(missing_ok=True)
    run(["ar", "rcs", lib, *made])
    return lib


def seed_zip(name: str, folder: str, out: Path) -> int:
    files = sorted(p for p in (ROOT / "tests" / "corpus" / folder).iterdir() if p.is_file())
    with zipfile.ZipFile(out / f"{name}_seed_corpus.zip", "w", zipfile.ZIP_DEFLATED) as z:
        for p in files:
            z.write(p, p.name)
    return len(files)


def cmd_build(args) -> int:
    out = Path(args.out or os.environ.get("OUT") or ROOT / "build" / "fuzz").resolve()
    out.mkdir(parents=True, exist_ok=True)
    work = Path(os.environ.get("WORK") or ROOT / "build" / "fuzz-work").resolve()   # not in OUT: it holds only the targets
    work.mkdir(parents=True, exist_ok=True)
    nim = find_nim(args)
    cc, cflags, link = toolchain()
    lib = build_zstd(work, cc, cflags)
    for name, (src, folder) in TARGETS.items():
        cmd = [nim, "c", "--hints:off", "--cc:clang", f"--clang.exe:{cc}", f"--clang.linkerexe:{cc}",
               "-d:release", "--mm:orc", "-d:useMalloc", "-d:zstdStatic", "--noMain:on",
               "-d:nosignalhandler", "--debugger:native", f"-p:{ROOT / 'src'}"]
        cmd += [f"--passC:{f}" for f in cflags]
        cmd += [f"--passL:{f}" for f in link] + [f"--passL:{lib}", f"-o:{out / name}",
                                                  f"--nimcache:{work / 'nimcache' / name}", ROOT / src]
        run(cmd)
        print(f"fuzz: {name}: seed corpus of {seed_zip(name, folder, out)} files", flush=True)
    return 0


def junit(name: str, seconds: int, failure: str) -> None:
    out = ROOT / "build" / f"fuzz_{name}.xml"
    out.parent.mkdir(parents=True, exist_ok=True)
    body = f"<failure message={quoteattr(failure)}/>" if failure else ""
    out.write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<testsuite name={quoteattr(name)} tests="1" failures="{1 if failure else 0}" errors="0" skipped="0">'
        f'<testcase classname="fuzz" name={quoteattr(f"{name} {seconds} s")}>{body}</testcase></testsuite>\n')


def cmd_run(args) -> int:
    name = args.name
    if name not in TARGETS:
        sys.exit(f"fuzz: unknown target {name} (known: {', '.join(TARGETS)})")
    out = Path(args.out or ROOT / "build" / "fuzz").resolve()
    binary = out / name
    if not binary.is_file():
        sys.exit(f"fuzz: {binary} is not built (run the build first)")
    corpus = ROOT / "build" / "fuzz-corpus" / name
    crashes = ROOT / "build" / "fuzz-crashes" / name
    shutil.rmtree(corpus, ignore_errors=True)
    shutil.copytree(ROOT / "tests" / "corpus" / TARGETS[name][1], corpus)
    crashes.mkdir(parents=True, exist_ok=True)
    cmd = [binary, "-print_final_stats=1", f"-artifact_prefix={crashes}/", corpus]
    cmd += [f"-max_total_time={args.seconds}"] if args.seconds > 0 else ["-runs=0"]
    print("+", " ".join(str(c) for c in cmd), flush=True)
    rc = subprocess.run([str(c) for c in cmd]).returncode
    found = sorted(p.name for p in crashes.iterdir())
    failure = ""
    if rc != 0:
        failure = f"exit status {rc}"
    if found:
        failure += f"; crash inputs: {', '.join(found)}"
    junit(name, args.seconds, failure.lstrip("; "))
    return 1 if failure else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build")
    b.add_argument("--out")
    b.add_argument("--nim")
    b.add_argument("--install-nim", metavar="DIR")
    r = sub.add_parser("run")
    r.add_argument("name")
    r.add_argument("--seconds", type=int, default=60)
    r.add_argument("--out")
    args = ap.parse_args()
    return cmd_build(args) if args.cmd == "build" else cmd_run(args)


if __name__ == "__main__":
    sys.exit(main())
