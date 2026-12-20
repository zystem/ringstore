#!/usr/bin/env python3
"""Downloads the zstd source release into build/deps/zstd (or into --dest DIR) and checks its SHA-256.

Only the standard library is used (urllib, hashlib, tarfile, pathlib).
The pinned hash is the one the release publishes next to the archive
(zstd-1.5.7.tar.gz.sha256 on the release page of github.com/facebook/zstd).
"""
import argparse
import hashlib
import sys
import tarfile
import urllib.request
from pathlib import Path

VERSION = "1.5.7"
URL = f"https://github.com/facebook/zstd/releases/download/v{VERSION}/zstd-{VERSION}.tar.gz"
SHA256 = "eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3"

root = Path(__file__).resolve().parent.parent
dest = root / "build" / "deps" / "zstd"


def main() -> int:
    global dest
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dest", help="where the source goes (default build/deps/zstd)")
    args = ap.parse_args()
    if args.dest:
        dest = Path(args.dest).resolve()
    if (dest / "lib" / "zstd.h").is_file():
        print(f"zstd {VERSION} is already in {dest}")
        return 0
    if not SHA256:
        print("SHA256 is not pinned in this script", file=sys.stderr)
        return 1
    dest.mkdir(parents=True, exist_ok=True)
    archive = dest / f"zstd-{VERSION}.tar.gz"
    with urllib.request.urlopen(URL, timeout=60) as r:
        data = r.read()
    got = hashlib.sha256(data).hexdigest()
    if got != SHA256:
        print(f"SHA-256 differs: got {got}, expected {SHA256}", file=sys.stderr)
        return 1
    archive.write_bytes(data)
    with tarfile.open(archive) as t:
        t.extractall(dest.parent / "zstd-unpack", filter="data")
    unpacked = dest.parent / "zstd-unpack" / f"zstd-{VERSION}"
    # move the tree to build/deps/zstd (the archive stays there too)
    for item in unpacked.iterdir():
        item.rename(dest / item.name)
    unpacked.rmdir()
    unpacked.parent.rmdir()
    print(f"zstd {VERSION}: {len(data)} bytes, SHA-256 {got}, in {dest}")
    return 0


sys.exit(main())
