# Making a release

Kind: how-to (for the maintainer). What it makes: the image
`ghcr.io/zystem/ringstore:X.Y.Z` and the chart
`oci://ghcr.io/zystem/charts/ringstore` version `X.Y.Z`
([helm.md](helm.md)). **No release has been cut yet (2026-12-11).**

## Steps

1. In one commit on `main`, set `version` and `appVersion` of
   [deploy/helm/ringstore/Chart.yaml](../deploy/helm/ringstore/Chart.yaml) to
   `X.Y.Z`. The chart's default image tag is the `appVersion`, so the two
   must be equal.
2. Tag that commit and push the tag (needs your yes in this project's rules,
   and publishes to a public registry; it cannot be undone cleanly):

   ```bash
   git tag vX.Y.Z && git push origin vX.Y.Z
   ```
3. The workflow [release.yml](../.github/workflows/release.yml) runs
   `tools/ci.py --musl` (the static build and every test), `tools/helm_check.py`,
   and then `tools/release.py`, which builds the `FROM scratch` image, packages
   the chart, and pushes both with the workflow's own `GITHUB_TOKEN`
   (permission `packages: write` for that job only). It fails, and pushes
   nothing, when the tag and `Chart.yaml` differ or a test fails. It prints
   `pushed ghcr.io/zystem/ringstore:X.Y.Z sha256:...` and the `helm push`
   result.
4. **Make both packages public once**: a package that GitHub creates is
   private. In the repository's packages (`ringstore` and `charts/ringstore`)
   set the visibility to public; until then `helm` and a cluster cannot pull
   them without a login.
5. Check from a machine with no login:

   ```bash
   helm show chart oci://ghcr.io/zystem/charts/ringstore --version X.Y.Z
   ```

## Try the build without pushing

```bash
python3 -I tools/ci.py --musl --install-nim build/nim
python3 -I tools/release.py --version 0.1.0 --no-push
```

Prints `built ghcr.io/zystem/ringstore:0.1.0`, `packaged ringstore-0.1.0.tgz (5181 bytes)` and
`--no-push: nothing was sent`. Needs `docker` and `helm`.

## What was run

**2026-12-11:** `tools/release.py --version 0.1.0 --no-push` on a developer
machine (the image built and the chart packaged); `--version 0.2.0` is
refused because `Chart.yaml` says 0.1.0.
**Not run:** the workflow itself, a push to `ghcr.io`, the visibility of the
packages, `helm show chart` from the registry. The first release is the
first run of all of them.
