# Supported versions

Kind: reference.

**The latest release is 0.3.6 (2026-12-19); 0.3.5 on 2026-12-17, 0.3.4 on 2026-12-16, 0.3.3, 0.3.2, 0.3.1, 0.3.0 and 0.2.1 were published on 2026-12-14, 0.2.0 on 2026-12-13, 0.1.1 and the first one, 0.1.0, on 2026-12-11.** 0.3.5 is
the supported one, and 0.2.1 for 30 days after 0.3.0 (until 2027-01-13), for High and Critical security problems only; the head of `main` is supported for development only.

| What | Supported | Notes |
|---|---|---|
| The latest release (from `0.1.0` on) | yes, fixes of every problem, security ones included | the image `ghcr.io/zystem/ringstore:X.Y.Z` and the chart of the same version ([releasing.md](releasing.md)) |
| The previous minor release | for 30 days after the new one, for High and Critical security problems only | |
| Older releases | no | upgrade to the latest |
| The head of `main` | yes | not for production |

A replica that repairs from peers needs peers of the same version when the
repair format changes; [CHANGELOG.md](../CHANGELOG.md) says so for the release
that changes it. The data files have a format number
([format.md](format.md)); a directory of a format the program does not know
is refused at start, never changed.

**Tested with:** Kubernetes 1.36 (Talos), 6 nodes, 3 replicas; Helm 3.20;
Nim 2.4.0 on Ubuntu 24.04 and the static musl build. Not run: other
Kubernetes versions, other Helm versions, aarch64.
