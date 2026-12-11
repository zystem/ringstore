# Verifying a release

Kind: how-to (for the user). **No release has been cut yet (2026-12-11), so
none of the commands below has been run on a real release**; the procedure
follows what [release.yml](../.github/workflows/release.yml) does, and the page
will be corrected with the first release.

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
binary, the chart and the image:

```bash
gh attestation verify ringstore-linux-amd64 -R zystem/ringstore
gh attestation verify oci://ghcr.io/zystem/ringstore:X.Y.Z -R zystem/ringstore
```

The SBOM and the VEX document carry the cosign signature only, no provenance
attestation; `gh attestation verify` on them says "Not Found", as expected.

## The tag

The tag `vX.Y.Z` is an annotated tag signed with an SSH key by the maintainer
who made the release. The public keys of the maintainers:

- `zystem`:

  ```
  ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHPp5WWSw0xFjlzPEtln90NY8dc7MUvkun/14yTINPM/
  ```

  fingerprint `SHA256:lW4afK66UsIcTD4xXiwz2vutEsLvEYqYk+pTx+MuPHo`; the same key
  is published on https://github.com/zystem.keys.
- `Juliesergienko`: to be added when they make a release.

To check a tag:

```bash
echo "10708003+zystem@users.noreply.github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHPp5WWSw0xFjlzPEtln90NY8dc7MUvkun/14yTINPM/" > allowed_signers
git -c gpg.ssh.allowedSignersFile=allowed_signers tag -v vX.Y.Z
```

It prints `Good "git" signature for ... with ED25519 key SHA256:lW4afK66...`.
The release assets are verified as above, independently of the tag.

## What was run

Nothing yet: there is no release. Not run: every command above.
