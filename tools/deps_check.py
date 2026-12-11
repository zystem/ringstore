#!/usr/bin/env python3
"""Checks the pinned dependencies (docs/security-policies.md) against the National Vulnerability Database and
against the latest upstream release.

    python3 -I tools/deps_check.py

For zstd and Nim (the versions pinned in tools/fetch_zstd.py and tools/ci.py) the NVD is asked for the CVEs that
list that exact version (by CPE name); a CVE is a failure. BearSSL (pinned by commit, not by version) has no
version to ask for: the CVEs of the product are only listed, for the maintainer to read. A newer upstream
release is printed as information, not a failure. A query that cannot be made (no network, a refusal) is a
failure too: the run says what it could not check. Writes build/deps_check.xml (JUnit; the exit code and the XML
are the verdict). The NVD allows 5 requests in 30 seconds without a key, so the queries are spaced.
"""
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import sbom  # noqa: E402

NVD = "https://services.nvd.nist.gov/rest/json/cves/2.0"
UA = "ringstore-deps-check"


def get_json(url, tries=3):
    last = None
    for n in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/json"})
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as e:
            last = e
            time.sleep(10 * (n + 1))
    raise RuntimeError(f"{url}: {last}")


def cves(cpe):
    q = urllib.parse.urlencode({"cpeName": cpe})
    time.sleep(7)
    d = get_json(f"{NVD}?{q}")
    return [v["cve"]["id"] for v in d.get("vulnerabilities", [])]


def latest_tag(repo):
    tags = get_json(f"https://api.github.com/repos/{repo}/tags?per_page=100")
    versions = []
    for t in tags:
        m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", t["name"])
        if m:
            versions.append((tuple(int(x) for x in m.groups()), t["name"]))
    return max(versions)[1] if versions else None


def main():
    nim = sbom.pin("tools/ci.py", r'^NIM_VERSION = "([^"]+)"', "NIM_VERSION")
    zstd = sbom.pin("tools/fetch_zstd.py", r'^VERSION = "([^"]+)"', "zstd VERSION")
    results = []          # (name, failure message or None)

    def case(name, fn):
        try:
            msg = fn()
        except Exception as e:                     # network, parse: the check could not be made
            msg = f"could not be checked: {e}"
        results.append((name, msg))
        print(("FAIL " if msg else "ok   ") + name + (f": {msg}" if msg else ""), flush=True)

    def no_cve(cpe):
        found = cves(cpe)
        return f"NVD lists {', '.join(found)}" if found else None

    case(f"zstd {zstd}: no CVE in the NVD", lambda: no_cve(f"cpe:2.3:a:facebook:zstandard:{zstd}:*:*:*:*:*:*:*"))
    case(f"nim {nim}: no CVE in the NVD", lambda: no_cve(f"cpe:2.3:a:nim-lang:nim:{nim}:*:*:*:*:*:*:*"))

    def info(repo, pinned):
        latest = latest_tag(repo)
        if latest and latest.lstrip("v") != pinned:
            print(f"info {repo}: pinned {pinned}, the latest tag is {latest}", flush=True)

    case("latest zstd release (information)", lambda: info("facebook/zstd", zstd))
    case("latest Nim release (information)", lambda: info("nim-lang/Nim", nim))
    print("info nim-bearssl is pinned by commit: read https://github.com/zystem/nim-bearssl and the BearSSL "
          "notices by hand before a release (docs/security-policies.md)", flush=True)

    suite = ET.Element("testsuite", name="deps_check", tests=str(len(results)),
                       failures=str(sum(1 for _, m in results if m)))
    for name, msg in results:
        tc = ET.SubElement(suite, "testcase", name=name)
        if msg:
            ET.SubElement(tc, "failure", message=msg)
    root = ET.Element("testsuites")
    root.append(suite)
    out = ROOT / "build" / "deps_check.xml"
    out.parent.mkdir(exist_ok=True)
    ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
    got = ET.parse(out).getroot().find("testsuite")
    bad = [t for t in got.iter("testcase") if t.find("failure") is not None]
    print(f"deps_check: {len(results)} cases, {len(bad)} not passed")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
