# Making a release

Kind: how-to (for the maintainer). What it makes: the image
`ghcr.io/zystem/ringstore:X.Y.Z`, the chart `oci://ghcr.io/zystem/charts/ringstore`
version `X.Y.Z` ([helm.md](helm.md)), and a GitHub release with the static
binary, the chart, the SBOM and the VEX document, every one signed
([verifying-releases.md](verifying-releases.md)). **No release has been cut
yet (2026-12-11).**

## Steps

1. In one commit on `main` (a pull request, like every change):
   - set `version` and `appVersion` of
     [deploy/helm/ringstore/Chart.yaml](../deploy/helm/ringstore/Chart.yaml) to
     `X.Y.Z` (the chart's default image tag is the `appVersion`);
   - in [CHANGELOG.md](../CHANGELOG.md) rename `## Unreleased` to
     `## X.Y.Z - DATE` and add a new empty `## Unreleased` above it. The text of
     the section is the release notes, and it must name every publicly known
     vulnerability fixed in the release with its CVE;
   - do the **checks before a release** of
     [security-policies.md](security-policies.md): the pinned dependencies are
     read against their security notices, and the findings are dealt with.
2. Tag that commit with a **signed annotated tag** and push it (publishes to a
   public registry; it cannot be undone cleanly, so it needs the owner's
   decision):

   ```bash
   git tag -s vX.Y.Z -m "ringstore X.Y.Z"
   git push origin vX.Y.Z
   ```

   `-s` signs with the key set by `git config gpg.format ssh` and
   `user.signingkey`; the public keys of the maintainers are listed in
   [verifying-releases.md](verifying-releases.md#the-tag).
3. The workflow [release.yml](../.github/workflows/release.yml) runs
   `tools/ci.py --musl` (the static build and every test),
   `tools/helm_check.py`, and then `tools/release.py`, which:
   - checks that the tag, `Chart.yaml` and `CHANGELOG.md` agree, and stops
     before it pushes anything when they do not;
   - builds the `FROM scratch` image (with `LICENSE`), packages the chart (with
     `LICENSE`), writes the SBOM (`tools/sbom.py`) and copies the VEX document
     (`vex/ringstore.openvex.json`);
   - pushes the image and the chart with the token of the run
     (`packages: write` for that job only);
   - signs the image, the chart and each file with cosign (keyless), and makes
     the GitHub release with the files and the `*.sigstore.json` bundles;
   - the next steps make build provenance attestations for the binary, the
     chart and the image.
4. **Make both packages public once**: a package that GitHub creates is
   private. In the repository's packages (`ringstore` and `charts/ringstore`)
   set the visibility to public; until then `helm` and a cluster cannot pull
   them without a login.
5. Verify the release as a user would, with
   [verifying-releases.md](verifying-releases.md), from a machine with no login,
   and write the result in that page with the date.

## Try the build without publishing

```bash
python3 -I tools/ci.py --musl --install-nim build/nim
python3 -I tools/release.py --version 0.1.0 --no-push
```

`--no-push` builds the image and makes the files in `build/dist`, and sends and
signs nothing. It stops with `CHANGELOG.md has no section '## 0.1.0' with text`
until step 1 is done. Needs `docker` and `helm`. When the changelog has the
section it prints `built ghcr.io/zystem/ringstore:0.1.0`, `packaged
ringstore-0.1.0.tgz (... bytes, with LICENSE)`, `sbom: ... (4 packages)`, the
list of files, and `--no-push: nothing was sent, nothing was signed`.

## What was run

**2026-12-11:** `tools/release.py --version 0.1.0 --no-push` on a developer
machine, with a changelog section made for the test and then restored: the
image built (it starts and prints its usage), the chart packaged with `LICENSE`
inside, the SBOM written with 4 packages; `--version 0.2.0` is refused because
`Chart.yaml` says 0.1.0; without the changelog section it stops.
**Not run:** the workflow, a push to `ghcr.io`, cosign signing, the attestations,
the GitHub release, the visibility of the packages, `helm show chart` from the
registry. The first release is the first run of all of them, and this page and
[verifying-releases.md](verifying-releases.md) must be corrected for what
breaks.
