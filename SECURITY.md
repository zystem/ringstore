# Security policy

ringstore holds the CPU and memory use of a cluster, reads the kubelets through the API server with a service account, and answers over mutual TLS. A report of a weakness is welcome and is read first.

## Reporting

- Use GitHub's private vulnerability reporting of this repository: [report a vulnerability](https://github.com/zystem/ringstore/security/advisories/new) (Security → Report a vulnerability).
- Do not put details of an unfixed problem into a public issue.
- Say what you saw, on which commit or release, and how to see it again; a failing test is the best report.

## Coordinated disclosure, and the timeframe

- **Acknowledgement** within 7 days of a report; an assessment (confirmed, not reproducible, not a vulnerability) within 14 days.
- **Fix**: a confirmed problem is fixed and tested first. For High and Critical severity the target is a release within 30 days; for the rest, the next release. The reporter is told when the fix is ready.
- **Disclosure**: after the fix is released, or after 90 days from the report if no fix is possible, whichever is first (earlier by agreement). The problem is then described in [CHANGELOG.md](CHANGELOG.md) and in a GitHub security advisory, with the reporter named if they wish. The data about found vulnerabilities is public there.
- **Contact**: the private reporting above is the security contact. GitHub shows those reports to the owner of a personal repository only, so when the owner does not answer within 7 days, open a **public issue that holds no details** ("security contact request"); the second maintainer then arranges a private channel with you, takes the report and fixes it with the same timeframe. Details of an unfixed problem never go into a public issue.

## What is supported

See [docs/supported-versions.md](docs/supported-versions.md). In short: the latest release and the head of `main`; a fix is made there. The latest release is 0.3.6 (2026-12-19).

## What helps a reviewer

- [docs/security.md](docs/security.md): what the user can and cannot expect, the threat model, and the assurance case.
- Tests are the specification: `python3 -I tools/ci.py` builds and runs every `tests/t_*.nim`; sanitizer runs are described in [docs/security.md](docs/security.md).
- How the project is run: [GOVERNANCE.md](GOVERNANCE.md).
