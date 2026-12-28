# Verifying a release

Kind: how-to (for the user). Run on the releases 0.1.0 and 0.1.1 on 2026-12-11, 0.2.0 on 2026-12-13, 0.2.1, 0.3.0, 0.3.1, 0.3.2 and 0.3.3 on 2026-12-14, 0.3.4 on 2026-12-16, 0.3.5 on 2026-12-17, 0.3.6 on 2026-12-19 (see the end
of the page for what passed and what did not).

Every release (a tag `vX.Y.Z`) is built by the release workflow on a
GitHub-hosted runner, never by hand ([releasing.md](releasing.md)). Verify
before you run it. A release that fails a check must not be used; report it as
in [../SECURITY.md](../SECURITY.md).

## The assets

Release `vX.Y.Z` (https://github.com/zystem/ringstore/releases): the static
binary `ringstore-linux-amd64` with `ringstore-linux-amd64.sha256`, the chart
`ringstore-X.Y.Z.tgz`, the SBOM `ringstore.spdx.json` (SPDX; the pinned
dependencies of [security.md](security.md)), the VEX document
`ringstore.openvex.json` (which known vulnerabilities do or do not affect the
release), and a `*.sigstore.json` bundle for each of them except the `.sha256`.
The image is `ghcr.io/zystem/ringstore:X.Y.Z`; the chart is also
`oci://ghcr.io/zystem/charts/ringstore` version `X.Y.Z`. The image and the
chart each carry a `LICENSE`.

## Integrity (the content is what was built)

```bash
echo "$(cut -d' ' -f1 ringstore-linux-amd64.sha256)  ringstore-linux-amd64" | sha256sum -c -
```

Prints `ringstore-linux-amd64: OK`.

## Authenticity and identity (who built it)

The signature is keyless (sigstore): the certificate names the workflow that
signed, and a public log records it. **The expected identity is the release
workflow of `zystem/ringstore` on a tag `vX.Y.Z`; the expected issuer is GitHub
Actions.**

```bash
cosign verify-blob \
  --bundle ringstore-linux-amd64.sigstore.json \
  --certificate-identity-regexp '^https://github.com/zystem/ringstore/.github/workflows/release.yml@refs/tags/v' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ringstore-linux-amd64
```

It prints `Verified OK`. The same for the chart, the SBOM and the VEX document
with their own bundles. The image and the chart in the registry:

```bash
cosign verify \
  --certificate-identity-regexp '^https://github.com/zystem/ringstore/.github/workflows/release.yml@refs/tags/v' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/zystem/ringstore:X.Y.Z
```

The build provenance (from which commit and run the file was built) of the
binary, the chart file `ringstore-X.Y.Z.tgz` and the image (the chart in the
registry has no attestation of its own, only the signature):

```bash
gh attestation verify ringstore-linux-amd64 -R zystem/ringstore
gh attestation verify oci://ghcr.io/zystem/ringstore:X.Y.Z -R zystem/ringstore
```

From the release after 0.3.6 the provenance is also a file of the release, next to the file it
describes (`ringstore-linux-amd64.intoto.jsonl`, `ringstore-X.Y.Z.tgz.intoto.jsonl`), so it can be
checked without the network lookup of GitHub: `gh attestation verify ringstore-linux-amd64 -R
zystem/ringstore --bundle ringstore-linux-amd64.intoto.jsonl`. **Not run:** no release has these files
yet.

The SBOM and the VEX document carry the cosign signature only, no provenance
attestation; `gh attestation verify` on them says "Not Found", as expected. A
downloaded binary has no execute bit: `chmod +x ringstore-linux-amd64`.

## The tag

The tag `vX.Y.Z` is an annotated tag signed with an SSH key by the maintainer
who made the release. The public keys of the maintainers:

- `zystem`:

  ```
  ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHPp5WWSw0xFjlzPEtln90NY8dc7MUvkun/14yTINPM/
  ```

  fingerprint `SHA256:lW4afK66UsIcTD4xXiwz2vutEsLvEYqYk+pTx+MuPHo`; the same key
  is published on https://github.com/zystem.keys.
- `Juliesergienko`:

  ```
  ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB7KC9/qbsWxk9Uhvxkzbp0bP8tr60UZM7a+DdjtddsN
  ```

  fingerprint `SHA256:CJ6sDaGpNVxXxgfEprcfe2dzmDGtEaJmmhc2vsnVSgU`. No tag has been
  signed with this key yet.

Both keys are lines of [allowed_signers](allowed_signers) (the file format of
`ssh-keygen`). The line of `Juliesergienko` has `*` as the principal, so a tag
of hers is accepted for any signer name, and `namespaces="git"`, so her key is accepted
for git signatures only.

To check a tag:

```bash
git -c gpg.ssh.allowedSignersFile=docs/allowed_signers tag -v vX.Y.Z
```

It prints `Good "git" signature for ... with ED25519 key SHA256:lW4afK66...`.
The release assets are verified as above, independently of the tag.

## What was run

**2026-12-19 on the release 0.3.6** (tag `v0.3.6` on `feb1afa`, workflow run 50542373783, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal (SHA-256 of the binary `0f970302...`); `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.6` and `ghcr.io/zystem/charts/ringstore:0.3.6`: passed (exit 0); `gh attestation verify` passed (exit 0) for the binary, the chart `.tgz` and the image; the binary holds the string `zstd: empty block`; `helm show chart` with no login (registry config empty): version and appVersion 0.3.6; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.6:** the install in a cluster.

**2026-12-17 on the release 0.3.5** (tag `v0.3.5` on `09fe964`, workflow run 50116695763, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal (SHA-256 of the binary `204ca831...d3d29`); `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.5` and `ghcr.io/zystem/charts/ringstore:0.3.5`: passed (exit 0); `gh attestation verify` passed (exit 0) for the binary, the chart `.tgz` and the image; the binary prints its usage and holds the strings `rate_repeated` and `repair_filled_kinds`; `helm show chart` with no login (registry config empty): version and appVersion 0.3.5; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.5:** the install in a cluster.

**2026-12-16 on the release 0.3.4** (tag `v0.3.4` on `01e5cf6`, workflow run 49907549600, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal (SHA-256 of the binary `6ac8df92...7024c`); `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.4` and `ghcr.io/zystem/charts/ringstore:0.3.4`: passed (exit 0); `gh attestation verify` passed (exit 0) for the binary, the chart `.tgz` and the image; the binary prints its usage and holds the strings `ready-port` and `peak_round_kib`; `helm show chart` with no login (registry config empty): version and appVersion 0.3.4; both manifests answer 200 to an anonymous token; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.4:** the install in a cluster.

**2026-12-14 on the release 0.3.3** (tag `v0.3.3` on `6b64668`, workflow run 49403171270, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.3` and `ghcr.io/zystem/charts/ringstore:0.3.3`: passed; `gh attestation verify` passed (exit 0) for the binary, the chart `.tgz` and the image; the binary prints its usage and has the same SHA-256 as the binary of 0.3.2 (the program did not change); `helm show chart` and `helm show values` with no login (registry config empty): version 0.3.3, values have `readinessProbe.timeoutSeconds: 5`; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.3:** the install in a cluster.

**2026-12-14 on the release 0.3.2** (tag `v0.3.2` on `824b371`, workflow run 49374664989, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.2` and `ghcr.io/zystem/charts/ringstore:0.3.2`: passed; `gh attestation verify` passed (exit 0) for the binary, the chart `.tgz` and the image; the binary prints its usage and holds the new stats fields `peak_seal_kib`, `peak_repair_work_kib` and `peak_round_kib` (checked as strings in the file); `helm show chart` with no login (registry config empty): version 0.3.2; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.2:** the install in a cluster.

**2026-12-14 on the release 0.3.1** (tag `v0.3.1` on `548051b`, workflow run 49213759012, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.1` and `ghcr.io/zystem/charts/ringstore:0.3.1`: passed; `gh attestation verify` passed for the binary, the chart `.tgz` and the image; the binary prints its usage; `helm show chart` with no login (registry config empty): version 0.3.1; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.1:** the install in a cluster.

**2026-12-14 on the release 0.3.0** (tag `v0.3.0` on `df1ce12`, workflow run 49197261017, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.3.0` and `ghcr.io/zystem/charts/ringstore:0.3.0`: passed; `gh attestation verify` passed for the binary, the chart `.tgz` and the image; the binary prints its usage and stops with `--signals was removed: ...` and `--events was removed: ...` when given those options; `helm show chart` and `helm show values` with no login (registry config empty): version 0.3.0, no `signals` in the values; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.3.0:** the install in a cluster.

**2026-12-14 on the release 0.2.1** (tag `v0.2.1` on `f5c3c43`, workflow run 49194392200, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.2.1` and `ghcr.io/zystem/charts/ringstore:0.2.1`: passed; `gh attestation verify` passed for the binary, the chart `.tgz` and the image; the binary prints its usage; `helm show chart` and `helm show values` with no login (registry config empty): version 0.2.1, values have `certManager`; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. The packages were already public, so step 4 of [releasing.md](releasing.md) was not needed. **Not run for 0.2.1:** the install in a cluster.

**2026-12-13 on the release 0.2.0** (tag `v0.2.0` on `7c05f7e`, workflow run 49161769802, success), from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for `ghcr.io/zystem/ringstore:0.2.0` and `ghcr.io/zystem/charts/ringstore:0.2.0`: passed; `gh attestation verify` passed for the binary, the chart `.tgz` and the image; the binary prints its usage; `helm show chart` and `helm show values` with no login (registry config empty): version 0.2.0, values have `signals`; `git tag -v` with only the `allowed_signers` of this page: `Good "git" signature` with `SHA256:lW4afK66...`. **Not run for 0.2.0:** the install in a cluster, the visibility of the packages through the API (the token has no `read:packages`; the anonymous `helm show` worked, which is the check that matters).

**2026-12-11 on the release 0.1.1**, from a fresh directory with the 9 files of `gh release download`: the `.sha256` comparison: equal; `cosign verify-blob` with the identity of the tag `v0.1.1` and the issuer above: `Verified OK` for the binary, the chart `.tgz`, the SBOM and the VEX document; `cosign verify` for the chart `ghcr.io/zystem/charts/ringstore:0.1.1` and the image `ghcr.io/zystem/ringstore:0.1.1`: passed; `gh attestation verify` passed for the binary, the chart `.tgz` and the image; the binary prints its usage; `helm show chart` with no login: version 0.1.1; `helm show values`: has `api.read`. **Not run for 0.1.1:** the install in a cluster, `git tag -v`.

The record of 0.1.0:

**2026-12-11 on the release 0.1.0**, from a fresh directory with files
downloaded by `gh release download` (9 files), cosign from `~/go/bin`:

- `sha256sum`-style comparison of `ringstore-linux-amd64` with its `.sha256`: equal.
- `cosign verify-blob` with the identity and the issuer above: `Verified OK`
  for the binary, the chart `.tgz`, the SBOM and the VEX document.
- `cosign verify` for `ghcr.io/zystem/ringstore:0.1.0` and for
  `ghcr.io/zystem/charts/ringstore:0.1.0`: passed.
- `gh attestation verify` passed for the binary, the chart `.tgz` and
  `oci://ghcr.io/zystem/ringstore:0.1.0`; for the chart reference
  `oci://ghcr.io/zystem/charts/ringstore:0.1.0` and for the SBOM it answers
  HTTP 404 ("Not Found"), as written above.
- The binary runs and prints its usage; the image pulled (user 65532, 2.2 MB).
- `helm show chart oci://ghcr.io/zystem/charts/ringstore --version 0.1.0` with
  no login: pulled.
- Install, upgrade and uninstall of the published chart with the published
  image on one cluster: see [helm.md](helm.md).

**Not run:** `git tag -v` on a machine that has only `allowed_signers` from this
page (it was run here with the same file), `govulncheck`-style scans (there is
no such tool for the binary), a second maintainer's signature, another
platform than linux/amd64.
