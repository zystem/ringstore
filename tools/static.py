#!/usr/bin/env python3
"""Builds a static ringstore (musl, zstd and BearSSL linked in).

    tools/static.py [--nim-bearssl DIR] [--out DIR] [TARGET ...]

A TARGET is src/ringstore.nim (the default) or a test, e.g. tests/t_core.nim;
the binary is named after the file and written to --out (build/musl).
Needs: musl-gcc, ar, nim, and the zstd source (fetched by tools/fetch_zstd.py).
Only the standard library of Python is used; programs run with argument lists.
"""
import argparse
import shutil
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
zstd_dir = root / "build" / "deps" / "zstd" / "lib"


def run(cmd: list[str]) -> None:
    print("+", " ".join(cmd), flush=True)
    subprocess.run(cmd, check=True)


def build_zstd(out: Path) -> Path:
    lib = out / "libzstd.a"
    if lib.is_file():
        return lib
    run([sys.executable, "-I", str(root / "tools" / "fetch_zstd.py")])
    objs = out / "zstd-obj"
    objs.mkdir(parents=True, exist_ok=True)
    made = []
    for sub in ("common", "compress", "decompress"):
        for c in sorted((zstd_dir / sub).glob("*.c")):
            o = objs / (sub + "_" + c.stem + ".o")
            run(["musl-gcc", "-O2", "-DZSTD_DISABLE_ASM", "-DZSTD_MULTITHREAD=0",
                 "-I", str(zstd_dir), "-I", str(zstd_dir / "common"),
                 "-c", "-o", str(o), str(c)])
            made.append(str(o))
    run(["ar", "rcs", str(lib)] + made)
    return lib


def is_static(binary: Path) -> bool:
    """True when the ELF file has no PT_INTERP and no PT_DYNAMIC header."""
    d = binary.read_bytes()
    if d[:4] != b"\x7fELF" or d[4] != 2:
        raise SystemExit(f"{binary}: not a 64-bit ELF file")
    phoff = int.from_bytes(d[32:40], "little")
    phentsize = int.from_bytes(d[54:56], "little")
    phnum = int.from_bytes(d[56:58], "little")
    kinds = {int.from_bytes(d[phoff + i * phentsize:phoff + i * phentsize + 4], "little")
             for i in range(phnum)}
    return 3 not in kinds and 2 not in kinds   # PT_INTERP = 3, PT_DYNAMIC = 2


def nim_flags(lib: Path) -> list[str]:
    """The options that make nim build against musl with zstd linked in."""
    return ["-d:musl", "-d:zstdStatic", "--cc:gcc", "--gcc.exe:musl-gcc",
            "--gcc.linkerexe:musl-gcc", "--passL:-static", f"--passL:{lib}"]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--nim-bearssl", default=str(root / "build" / "deps" / "nim-bearssl"))
    ap.add_argument("--out", default=str(root / "build" / "musl"))
    ap.add_argument("targets", nargs="*", default=["src/ringstore.nim"])
    a = ap.parse_args()
    if shutil.which("musl-gcc") is None or shutil.which("nim") is None:
        print("musl-gcc and nim are needed", file=sys.stderr)
        return 1
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    lib = build_zstd(out)
    for t in a.targets:
        src = root / t
        exe = out / src.stem
        run(["nim", "c", "--hints:off", "-d:release", "--mm:orc", "-d:useMalloc"]
            + nim_flags(lib) + [
             f"--path:{root / 'src'}", f"--path:{a.nim_bearssl}",
             f"-o:{exe}", str(src)])
        if not is_static(exe):
            print(f"{exe} is not static", file=sys.stderr)
            return 1
        print(f"{exe}: static, {exe.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
