#!/usr/bin/env python3
"""Builds the image and the chart of a release and pushes both to ghcr.io (docs/releasing.md).

    python3 -I tools/release.py --version 0.1.0 [--no-push]

The version must be the `version` and the `appVersion` of deploy/helm/ringstore/Chart.yaml. The binary is
build/ringstore-musl, made by `python3 -I tools/ci.py --musl` (the workflow does that first, so a release is
never made from code whose tests did not pass). With --no-push the image is built and the chart is packaged
and nothing is sent anywhere. Pushing reads the token from the environment variable GITHUB_TOKEN and the
owner from GITHUB_REPOSITORY_OWNER; the token goes to docker and helm on their standard input.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHART = ROOT / "deploy" / "helm" / "ringstore"
REGISTRY = "ghcr.io"


def run(*cmd, stdin=None):
    r = subprocess.run([str(c) for c in cmd], input=stdin, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"{cmd[0]} {cmd[1] if len(cmd) > 1 else ''} failed ({r.returncode}):\n{r.stdout}{r.stderr}")
    return r.stdout + r.stderr


def chart_field(name):
    m = re.search(rf'^{name}:\s*"?([^"\s#]+)"?', (CHART / "Chart.yaml").read_text(), re.M)
    if not m:
        sys.exit(f"Chart.yaml has no {name}")
    return m.group(1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", required=True)
    ap.add_argument("--no-push", action="store_true")
    a = ap.parse_args()
    version = a.version.removeprefix("v")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        sys.exit(f"--version must look like 1.2.3, got {a.version!r}")
    for name in ("version", "appVersion"):
        if chart_field(name) != version:
            sys.exit(f"Chart.yaml {name} is {chart_field(name)}, not {version}: change it in the commit that is tagged")
    binary = ROOT / "build" / "ringstore-musl"
    if not binary.exists():
        sys.exit(f"{binary} does not exist: run `python3 -I tools/ci.py --musl` first")
    owner = os.environ.get("GITHUB_REPOSITORY_OWNER", "zystem").lower()
    image = f"{REGISTRY}/{owner}/ringstore"
    charts = f"oci://{REGISTRY}/{owner}/charts"

    ctx = ROOT / "build" / "release-image"
    shutil.rmtree(ctx, ignore_errors=True)
    ctx.mkdir(parents=True)
    shutil.copy(binary, ctx / "ringstore")
    (ctx / "Dockerfile").write_text('FROM scratch\nCOPY ringstore /ringstore\nUSER 65532:65532\nENTRYPOINT ["/ringstore"]\n')
    run("docker", "build", "--tag", f"{image}:{version}", "--label",
        f"org.opencontainers.image.source=https://github.com/{owner}/ringstore", "--", ctx)
    print(f"built {image}:{version}")
    out = ROOT / "build" / "release-chart"
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir()
    run("helm", "package", CHART, "--destination", out)
    package = out / f"ringstore-{version}.tgz"
    assert package.exists(), package
    print(f"packaged {package.name} ({package.stat().st_size} bytes)")
    if a.no_push:
        print("--no-push: nothing was sent")
        return
    token = os.environ.get("GITHUB_TOKEN")
    if not token:
        sys.exit("GITHUB_TOKEN is not set")
    actor = os.environ.get("GITHUB_ACTOR", owner)
    run("docker", "login", REGISTRY, "--username", actor, "--password-stdin", stdin=token)
    pushed = run("docker", "push", f"{image}:{version}")
    digest = re.search(r"digest: (sha256:[0-9a-f]{64})", pushed)
    print(f"pushed {image}:{version} {digest.group(1) if digest else '(digest not found)'}")
    run("helm", "registry", "login", REGISTRY, "--username", actor, "--password-stdin", stdin=token)
    pushed = run("helm", "push", package, charts)
    print(pushed.strip())


if __name__ == "__main__":
    main()
