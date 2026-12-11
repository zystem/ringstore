#!/usr/bin/env python3
"""Checks that every commit in BASE..HEAD carries a `Signed-off-by:` line (DCO.md). Bots are exempt.

    python3 -I tools/dco_check.py BASE HEAD

Reads the commits with `git log` (a program the language cannot replace) and the message of each with the
Python parser below; exit status 0 only when every commit that is not a bot's and not a merge has the line.
"""
import re
import subprocess
import sys

SEP = "\x1e"
FIELD = "\x1f"


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: dco_check.py BASE HEAD")
    base, head = sys.argv[1:]
    out = subprocess.run(["git", "log", "--no-merges", f"--format={SEP}%H{FIELD}%an{FIELD}%ae{FIELD}%B", f"{base}..{head}"],
                         capture_output=True, text=True, check=True).stdout
    bad = []
    n = 0
    for rec in out.split(SEP):
        if not rec.strip():
            continue
        sha, name, email, body = rec.split(FIELD, 3)
        n += 1
        if name.endswith("[bot]") or email.endswith("[bot]@users.noreply.github.com"):
            continue
        if not re.search(r"^Signed-off-by: .+ <.+@.+>\s*$", body, re.M):
            bad.append(sha[:12])
    print(f"dco: {n} commits, {len(bad)} without Signed-off-by")
    for s in bad:
        print(f"  {s}")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
