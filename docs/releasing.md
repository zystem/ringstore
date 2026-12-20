# Making a release

Kind: how-to (for the maintainer). What it makes: the image
`ghcr.io/zystem/ringstore:X.Y.Z`, the chart `oci://ghcr.io/zystem/charts/ringstore`
version `X.Y.Z` ([helm.md](helm.md)), and a GitHub release with the static
binary, the chart, the SBOM and the VEX document, every one signed
([verifying-releases.md](verifying-releases.md)). **The first release, 0.1.0, and 0.1.1
were made on 2026-12-11.**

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
     chart and the image, and `tools/attach_provenance.py` adds the bundle of
     the binary and of the chart to the release as `<file>.intoto.jsonl`
     (11 assets from the first release made with this step; the releases
     before it have 9).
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

**2026-12-11, the release 0.1.0** (tag `v0.1.0` on `45e6d1c`, signed with the
SSH key of `zystem`; `git tag -v` with the allowed signers: good signature).
The workflow ran once, 11 steps, all passed: the static build and every test,
the chart check, `tools/release.py` (push of the image and the chart, signing,
the GitHub release with 9 assets), and the attestations of the files and of the
image. The packages were public at once (the chart pulled with no login). The
checks of [verifying-releases.md](verifying-releases.md) were then run on the
assets; the result is in that page. `tools/release.py --no-push` had been run
before on a developer machine.
**2026-12-19, the release 0.3.6** (tag `v0.3.6` on `feb1afa`, the merge of the release PR, signed with the same key): the workflow ran once and succeeded (run 50542373783, 3 min 23 s), 9 assets; [verifying-releases.md](verifying-releases.md) was run on them. The packages were already public. The change: two fixes found by the new fuzz targets (an empty compressed payload in a peer's answer; a kubelet line with a very long number). The release PR showed that a required check with a path filter is never reported on a pull request that touches no such path and blocks the merge: `cflite_pr.yml` now has no path filter.

**2026-12-17, the release 0.3.5** (tag `v0.3.5` on `09fe964`, the merge of the release PR, signed with the same key): the workflow ran once and succeeded (run 50116695763), 9 assets; [verifying-releases.md](verifying-releases.md) was run on them. The packages were already public. The change: two fields of the stats line, `rate_repeated` and `repair_filled_kinds`.

**2026-12-16, the release 0.3.4** (tag `v0.3.4` on `01e5cf6`, the merge of the release PR, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them. The packages were already public. Changes: the replica port is served by `--workers` threads and the probe has its own port (`--ready-port`), and the block codec refuses sums that overflow.

**2026-12-14, the release 0.3.3** (tag `v0.3.3` on `6b64668`, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them. Only the chart changed (the readiness probe): the binary has the same SHA-256 as the one of 0.3.2.

**2026-12-14, the release 0.3.2** (tag `v0.3.2` on `824b371`, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them. The tag is on the merge of the release PR, not on the head of `main` (the merge of a documents-only change, PR 48, came after it).

**2026-12-14, the release 0.3.1** (tag `v0.3.1` on `548051b`, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them.

**2026-12-14, the release 0.3.0** (tag `v0.3.0` on `df1ce12`, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them.

**2026-12-14, the release 0.2.1** (tag `v0.2.1` on `f5c3c43`, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them. The tag is on the merge of the release PR, not on the head of `main` (a later change, the removal of the switches `--signals` and `--events`, is not in it).

**2026-12-13, the release 0.2.0** (tag `v0.2.0` on `7c05f7e`, signed with the same key): the workflow ran once and succeeded, 9 assets; [verifying-releases.md](verifying-releases.md) was run on them.

**2026-12-11, the release 0.1.1** (tag `v0.1.1` on `a4d27a4`, signed with the same key): the workflow ran once, 11 steps, all passed, 9 assets; [verifying-releases.md](verifying-releases.md) was run on the assets. **Not run:** a release with a different maintainer's key, the signing key of the second maintainer, a
release with a vulnerability to name in the changelog.
