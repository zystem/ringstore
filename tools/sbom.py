#!/usr/bin/env python3
"""Writes the software bill of materials (SPDX 2.3, JSON) of a release from what the repository pins:
the Nim compiler (tools/ci.py), nim-bearssl (ringstore.nimble) and zstd (tools/fetch_zstd.py). BearSSL
itself comes with nim-bearssl as a submodule; the SBOM names it under the commit of nim-bearssl.

    python3 -I tools/sbom.py --version 0.1.0 --out build/dist/ringstore.spdx.json
"""
import argparse
import datetime
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def pin(path, pattern, what):
    m = re.search(pattern, (ROOT / path).read_text(), re.M)
    if not m:
        sys.exit(f"sbom: {what} not found in {path}")
    return m.group(1)


def pkg(spdx_id, name, version, download, checksum=None, comment=None):
    p = {"SPDXID": spdx_id, "name": name, "versionInfo": version, "downloadLocation": download,
         "filesAnalyzed": False, "licenseConcluded": "NOASSERTION", "licenseDeclared": "NOASSERTION",
         "copyrightText": "NOASSERTION"}
    if checksum:
        p["checksums"] = [{"algorithm": "SHA256", "checksumValue": checksum}]
    if comment:
        p["comment"] = comment
    return p


def build(version, created):
    nim = pin("tools/ci.py", r'^NIM_VERSION = "([^"]+)"', "NIM_VERSION")
    nim_release = pin("tools/ci.py", r'^NIM_RELEASE = "([^"]+)"', "NIM_RELEASE")
    nim_deb = pin("tools/ci.py", r'^NIM_DEB = "([^"]+)"', "NIM_DEB")
    nim_sha = pin("tools/ci.py", r'^NIM_DEB_SHA256 = "([0-9a-f]{64})"', "NIM_DEB_SHA256")
    bear = pin("ringstore.nimble", r"nim-bearssl#([0-9a-f]{40})", "the nim-bearssl commit")
    zstd = pin("tools/fetch_zstd.py", r'^VERSION = "([^"]+)"', "zstd VERSION")
    zstd_sha = pin("tools/fetch_zstd.py", r'^SHA256 = "([0-9a-f]{64})"', "zstd SHA256")
    ringstore = pkg("SPDXRef-ringstore", "ringstore", version, f"git+https://github.com/zystem/ringstore@v{version}")
    ringstore["licenseDeclared"] = "MIT"
    pkgs = [
        ringstore,
        pkg("SPDXRef-nim-bearssl", "nim-bearssl", bear, f"git+https://github.com/zystem/nim-bearssl@{bear}",
            comment="BearSSL (TLS 1.2 and 1.3, MIT) is its submodule; linked into the binary."),
        pkg("SPDXRef-zstd", "zstd", zstd, f"https://github.com/facebook/zstd/releases/download/v{zstd}/zstd-{zstd}.tar.gz",
            zstd_sha, "BSD-3-Clause or GPL-2.0, linked statically into the binary."),
        pkg("SPDXRef-nim", "nim", nim, f"https://github.com/zystem/nim-pkg/releases/download/{nim_release}/{nim_deb}", nim_sha,
            f"The compiler: a build tool, not part of the binary. /opt/nim of the package {nim_deb} of the release {nim_release} "
            "of zystem/nim-pkg; the checksum is of that file."),
    ]
    rels = [{"spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES", "relatedSpdxElement": "SPDXRef-ringstore"},
            {"spdxElementId": "SPDXRef-ringstore", "relationshipType": "STATIC_LINK", "relatedSpdxElement": "SPDXRef-nim-bearssl"},
            {"spdxElementId": "SPDXRef-ringstore", "relationshipType": "STATIC_LINK", "relatedSpdxElement": "SPDXRef-zstd"},
            {"spdxElementId": "SPDXRef-nim", "relationshipType": "BUILD_TOOL_OF", "relatedSpdxElement": "SPDXRef-ringstore"}]
    return {"spdxVersion": "SPDX-2.3", "dataLicense": "CC0-1.0", "SPDXID": "SPDXRef-DOCUMENT",
            "name": f"ringstore-{version}", "documentNamespace": f"https://github.com/zystem/ringstore/releases/tag/v{version}",
            "creationInfo": {"created": created, "creators": ["Tool: ringstore tools/sbom.py"]},
            "packages": pkgs, "relationships": rels}


def main_for(version, out):
    """Write the SBOM of `version` to the file `out` (used by tools/release.py)."""
    created = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    doc = build(version, created)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(doc, indent=2) + "\n")
    print(f"sbom: {out} ({len(doc['packages'])} packages)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", required=True)
    ap.add_argument("--out", required=True, type=Path)
    a = ap.parse_args()
    main_for(a.version, a.out)


if __name__ == "__main__":
    main()
