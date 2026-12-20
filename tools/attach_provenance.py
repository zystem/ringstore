#!/usr/bin/env python3
"""Adds the build provenance of the release files to the GitHub release (docs/releasing.md).

    python3 -I tools/attach_provenance.py --tag v0.3.6 --bundle PATH --file NAME [--bundle PATH --file NAME ...]

`actions/attest-build-provenance` writes a bundle for each file it attests (its output `bundle-path`). This
copies each bundle to NAME + ".intoto.jsonl" (for example ringstore-linux-amd64.intoto.jsonl) and uploads the
copies to the release TAG, so that a reader, and the Scorecard check Signed-Releases, find the provenance next
to the file. A NAME may hold `{version}`, which becomes the tag without its `v` (ringstore-{version}.tgz). The token comes from the environment variable GITHUB_TOKEN and goes to gh in its environment.
The copies are made in a new temporary folder that is removed at the end. With --dry-run nothing is uploaded
and the command is printed.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True)
    ap.add_argument("--bundle", action="append", required=True)
    ap.add_argument("--file", action="append", required=True)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    if len(args.bundle) != len(args.file):
        sys.exit("--bundle and --file must come in pairs")
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token and not args.dry_run:
        sys.exit("GITHUB_TOKEN is not set")
    with tempfile.TemporaryDirectory(prefix="provenance-") as tmp:
        copies = []
        for bundle, name in zip(args.bundle, args.file):
            src = Path(bundle)
            if not src.is_file() or src.stat().st_size == 0:
                sys.exit(f"the bundle {src} is missing or empty")
            name = name.replace("{version}", args.tag.removeprefix("v"))
            if "/" in name or name.startswith("-"):
                sys.exit(f"not a file name: {name}")
            dst = Path(tmp) / f"{name}.intoto.jsonl"
            shutil.copyfile(src, dst)
            copies.append(str(dst))
        cmd = ["gh", "release", "upload", args.tag, *copies]
        if args.dry_run:
            print(" ".join(cmd))
            return
        r = subprocess.run(cmd, env=dict(os.environ, GH_TOKEN=token))
        if r.returncode != 0:
            sys.exit(f"gh release upload failed with {r.returncode}")
        print("uploaded", ", ".join(Path(c).name for c in copies))


if __name__ == "__main__":
    main()
