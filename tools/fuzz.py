#!/usr/bin/env python3
"""Builds the libFuzzer targets of fuzz/ and fuzzes them (docs/fuzzing.md).

    python3 -I tools/fuzz.py --seconds N --corpus DIR --crashes DIR [--cache DIR] --junit FILE [--out DIR] [--nim PATH | --install-nim DIR]
    python3 -I tools/fuzz.py build [--out DIR] [--cache DIR] [--nim PATH | --install-nim DIR]

The first form is the one contract every runner calls (Buildbot, CiNim, a pull
request): it builds the targets itself and divides N seconds among them.
  --corpus DIR   outlives the run: DIR/<target>/. An empty folder is seeded from
                 tests/corpus/<kind>; at the end it is merged (-merge=1) so that it does not
                 grow without end.
  --crashes DIR  DIR/<target>/ holds the saved crashes; they and the regression corpus of the
                 repository are replayed first, and each new failing input is written there.
  --cache DIR    a folder the runner gives, which outlives the run but may be wiped at any time: the zstd
                 source, libzstd.a, the Nim cache and the temporary folder of the merge go here and nowhere
                 else (not into --corpus). Without it they go to build/ in the checkout.
  --junit FILE   one test case per target, with the properties seconds_requested,
                 seconds_measured, execs, corpus_files; a crash is a failure, a target that did
                 not run is an error.
Exit 0 only when no target failed and each one measured at least 90 % of its seconds
(--seconds 0 only replays). Before an AddressSanitizer build it stops when vm.mmap_rnd_bits is
above 28. The run itself uses no network and no token; the build fetches the pinned zstd source
(tools/fetch_zstd.py) before the fuzzing starts, into --cache (build/deps without it).

The second form only builds (one binary per target in --out, default build/fuzz, with a seed
corpus zip next to it). Inside ClusterFuzzLite (.clusterfuzzlite/build.sh) the compiler and the
flags come from its environment: CC, CFLAGS, LIB_FUZZING_ENGINE, OUT, WORK (libzstd.a and the Nim
cache go to WORK, build/fuzz-work without it). Without them: clang, AddressSanitizer and
UndefinedBehaviorSanitizer.
"""

import argparse
import importlib.util
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path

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
    if found:
        return found
    # a runner with clang and python3 only (the short run of a pull request): the pinned Nim, checked by
    # its SHA-256, goes into --cache (a folder that may be wiped), or into build/ without it
    dest = Path(args.cache).resolve() / "nim" if getattr(args, "cache", None) else ROOT / "build" / "nim"
    return str(load_ci().install_nim(dest))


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


def build_zstd(work: Path, cc: str, cflags: list, zsrc: Path) -> Path:
    """libzstd.a from the pinned source, with the same flags as the targets (it is linked in, no shared library)."""
    lib = work / "libzstd.a"
    run([sys.executable, "-I", ROOT / "tools" / "fetch_zstd.py", "--dest", zsrc])
    zdir = zsrc / "lib"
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
    cache = Path(args.cache).resolve() if getattr(args, "cache", None) else None
    # the zstd source and the work folder are caches: under --cache when the runner gives one; not in OUT (only the targets)
    work = Path(os.environ.get("WORK") or (cache / "fuzz-work" if cache else ROOT / "build" / "fuzz-work")).resolve()
    zsrc = cache / "zstd" if cache else ROOT / "build" / "deps" / "zstd"
    work.mkdir(parents=True, exist_ok=True)
    nim = find_nim(args)
    cc, cflags, link = toolchain()
    lib = build_zstd(work, cc, cflags, zsrc)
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


MIN_SHARE = 0.9          # each target must measure at least this part of its seconds


def check_mmap_rnd(cflags) -> None:
    """An ASan binary built with an old libasan crashes at start when vm.mmap_rnd_bits is above 28."""
    if not any("address" in f for f in cflags if f.startswith("-fsanitize")):
        return
    try:
        bits = int(Path("/proc/sys/vm/mmap_rnd_bits").read_text())
    except (OSError, ValueError) as e:
        print(f"fuzz: could not read vm.mmap_rnd_bits ({e}); not checked", flush=True)
        return
    if bits > 28:
        sys.exit(f"fuzz: vm.mmap_rnd_bits is {bits}, above 28: an AddressSanitizer binary can crash at "
                 "start; the owner sets it with sysctl vm.mmap_rnd_bits=28")


def libfuzzer(binary: Path, args: list, seconds: float = 0):
    """Runs one target; returns (exit status, executed units, seconds measured)."""
    cmd = [str(binary), "-print_final_stats=1", *[str(a) for a in args]]
    print("+", " ".join(cmd), flush=True)
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    execs = 0
    for line in p.stdout:          # libFuzzer's own statistics line, the only place the count is given
        print(line, end="", flush=True)
        m = re.match(r"stat::number_of_executed_units:\s*(\d+)", line)
        if m:
            execs = int(m.group(1))
    rc = p.wait()
    return rc, execs, time.monotonic() - t0


def files_in(d: Path) -> list:
    return sorted(p for p in d.rglob("*") if p.is_file()) if d.is_dir() else []


def fuzz_target(name: str, folder: str, binary: Path, seconds: int, corpus: Path, crashes: Path, scratch: Path) -> dict:
    """Replays, fuzzes and merges one target; the dict is its JUnit case."""
    res = {"name": name, "seconds_requested": seconds, "seconds_measured": 0.0, "execs": 0,
           "corpus_files": 0, "failure": "", "error": ""}
    if not binary.is_file():
        res["error"] = f"{binary} was not built"
        return res
    cdir, xdir = corpus / name, crashes / name
    cdir.mkdir(parents=True, exist_ok=True)
    xdir.mkdir(parents=True, exist_ok=True)
    seed = ROOT / "tests" / "corpus" / folder
    if not files_in(cdir):
        for p in files_in(seed):
            shutil.copy2(p, cdir / p.name)
    before = {p.name for p in files_in(xdir)}
    # replay: the regression corpus of the repository and the crashes saved earlier
    if files_in(seed) or files_in(xdir):        # folders, not files: a long list of operands is no argument list
        rc, _, _ = libfuzzer(binary, ["-runs=0", seed, xdir])
        if rc != 0:
            res["failure"] = f"replay of the saved inputs: exit status {rc}"
            return res
    if seconds > 0:
        rc, execs, spent = libfuzzer(binary, [f"-max_total_time={seconds}", f"-artifact_prefix={xdir}/", cdir])
        res["execs"], res["seconds_measured"] = execs, spent
        new = sorted({p.name for p in files_in(xdir)} - before)
        if rc != 0:
            res["failure"] = f"exit status {rc}" + (f"; crash inputs: {', '.join(new)}" if new else "")
        elif spent < MIN_SHARE * seconds:
            res["error"] = f"measured {spent:.0f} s of {seconds} s (less than {MIN_SHARE:.0%})"
        # merge the corpus so that it does not grow without end (a run that crashed keeps it as it is)
        if not res["failure"] and files_in(cdir):
            merged = scratch / f"{name}.merge"       # not in the corpus folder: it holds the corpus only
            shutil.rmtree(merged, ignore_errors=True)
            merged.mkdir(parents=True)
            rc, _, _ = libfuzzer(binary, ["-merge=1", merged, cdir])
            if rc == 0 and files_in(merged):
                shutil.rmtree(cdir)
                shutil.move(merged, cdir)
            else:
                shutil.rmtree(merged, ignore_errors=True)
                res["error"] = res["error"] or f"merge of the corpus: exit status {rc}"
    res["corpus_files"] = len(files_in(cdir))
    return res


def write_junit(path: Path, cases: list) -> None:
    suite = ET.Element("testsuite", name="fuzz", tests=str(len(cases)),
                       failures=str(sum(1 for c in cases if c["failure"])),
                       errors=str(sum(1 for c in cases if c["error"] and not c["failure"])), skipped="0")
    for c in cases:
        case = ET.SubElement(suite, "testcase", classname="fuzz", name=c["name"])
        props = ET.SubElement(case, "properties")
        for k in ("seconds_requested", "seconds_measured", "execs", "corpus_files"):
            v = c[k]
            ET.SubElement(props, "property", name=k, value=f"{v:.1f}" if isinstance(v, float) else str(v))
        if c["failure"]:
            ET.SubElement(case, "failure", message=c["failure"])
        elif c["error"]:
            ET.SubElement(case, "error", message=c["error"])
    path.parent.mkdir(parents=True, exist_ok=True)
    ET.indent(suite)
    path.write_text('<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(suite, encoding="unicode") + "\n")


def cmd_fuzz(args) -> int:
    _, cflags, _ = toolchain()
    check_mmap_rnd(cflags)
    corpus, crashes = Path(args.corpus).resolve(), Path(args.crashes).resolve()
    corpus.mkdir(parents=True, exist_ok=True)
    crashes.mkdir(parents=True, exist_ok=True)
    out = Path(args.out or ROOT / "build" / "fuzz").resolve()
    args.out = str(out)
    cmd_build(args)
    scratch = Path(args.cache).resolve() / "merge" if args.cache else ROOT / "build" / "fuzz-merge"
    scratch.mkdir(parents=True, exist_ok=True)
    each = args.seconds // len(TARGETS)
    cases = [fuzz_target(name, folder, out / name, each, corpus, crashes, scratch)
             for name, (_, folder) in TARGETS.items()]
    write_junit(Path(args.junit), cases)
    bad = [c["name"] for c in cases if c["failure"] or c["error"]]
    for c in cases:
        print(f"fuzz: {c['name']}: {c['seconds_measured']:.0f}/{c['seconds_requested']} s, {c['execs']} execs, "
              f"{c['corpus_files']} corpus files{', FAILED: ' + c['failure'] if c['failure'] else ''}"
              f"{', ERROR: ' + c['error'] if c['error'] else ''}", flush=True)
    return 1 if bad else 0


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "build":
        ap = argparse.ArgumentParser(prog="fuzz.py build")
        ap.add_argument("--out")
        ap.add_argument("--cache")
        ap.add_argument("--nim")
        ap.add_argument("--install-nim", metavar="DIR")
        return cmd_build(ap.parse_args(sys.argv[2:]))
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seconds", type=int, required=True, help="seconds for all targets together (0 only replays)")
    ap.add_argument("--corpus", required=True, help="folder that outlives the run, DIR/<target>/")
    ap.add_argument("--crashes", required=True, help="folder for the failing inputs, DIR/<target>/")
    ap.add_argument("--cache", help="folder that outlives the run but may be wiped: dependencies and build caches")
    ap.add_argument("--junit", required=True, help="JUnit XML file to write")
    ap.add_argument("--out", help="where the binaries go (default build/fuzz)")
    ap.add_argument("--nim")
    ap.add_argument("--install-nim", metavar="DIR")
    return cmd_fuzz(ap.parse_args())


if __name__ == "__main__":
    sys.exit(main())
