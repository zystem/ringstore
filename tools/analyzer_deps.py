#!/usr/bin/env python3
"""Puts the nimble packages of ringstore where nim-analyzer looks for them.

Called by the shared workflow nim-analyzer.yml of zystem/ci (input `deps-script`). The folder is
$NIM_ANALYZER_DEPS; each package goes into a folder of its own there. The only package is
nim-bearssl, the commit pinned in ringstore.nimble, fetched by the same code as tools/ci.py.

Run by hand:  NIM_ANALYZER_DEPS=/some/empty/folder python3 -I tools/analyzer_deps.py
"""
import importlib.util
import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent


def main() -> int:
    target = os.environ.get("NIM_ANALYZER_DEPS", "")
    if not target:
        sys.exit("analyzer_deps: NIM_ANALYZER_DEPS is not set")
    spec = importlib.util.spec_from_file_location("ringstore_ci", HERE / "ci.py")
    if spec is None or spec.loader is None:
        sys.exit("analyzer_deps: cannot load tools/ci.py")
    ci = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ci)
    dest = ci.fetch_bearssl(Path(target) / "nim-bearssl")
    print(f"analyzer_deps: nim-bearssl {ci.pinned_bearssl()} in {dest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
