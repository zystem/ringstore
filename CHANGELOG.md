# Changelog

User-visible changes, newest first. How a release is made: [docs/releasing.md](docs/releasing.md); how to verify one: [docs/verifying-releases.md](docs/verifying-releases.md).

## Unreleased

## 0.1.0 - 2026-12-11

The first release. No publicly known vulnerability is fixed in it. What it holds, newest first:

- **Added** the policies and the release machinery: keyless signing of the image, the chart and the files, an SBOM, a VEX document, build provenance (#14); governance, the security policy, DCO, the threat model and the assurance case (#13).

- **Added** a README, an index of the documents, `tools/demo.py` (a try-it without a cluster), `tools/docs_check.py`, and a release workflow that publishes the image and the chart to ghcr.io on a tag (#12).
- **Added** a Helm chart `deploy/helm/ringstore` with a values schema (#11).
- **Added** pod labels for `?labelSelector=` of the metrics API, kept in memory only when the API is on (#10).
- **Added** the `metrics.k8s.io/v1beta1` API for `kubectl top` and the HPA: `--api-port`, `--api-client-ca`, `--api-cert`, `--api-key`, `--api-allowed-names`, `--api-max-age` (#9).
- **Added** a static musl build and a `FROM scratch` image; **faster repair** of big units, with `--api` unchanged (#8). A replica with the new repair batch needs a peer of the same version.
- **Added** `--bind=IPV4` for the read API (#7).
- **Added** a clock check against the cluster (`--max-clock-skew`) (#6).
- **Added** readiness (`/readyz`, `ringstore ready`) (#5).
- **Changed** the data files to format 2 (#4).
- **Added** lanes: workloads stitched at read time (#3).
- **Added** CI (#2) and replica repair (#1).
