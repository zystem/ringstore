# Security policies

Kind: reference (the rules the project follows). The threat model is in
[security.md](security.md); reporting is in [../SECURITY.md](../SECURITY.md).
**What is enforced by a tool and what is done by hand is said for each rule;
a rule that no tool enforces yet is marked.**

## Secrets and credentials

- **What the project holds.** None in the repository, and none in CI beyond the
  token of a workflow run (`GITHUB_TOKEN`, short-lived, limited by the
  `permissions:` of the job). Signing is keyless: there is no signing key to
  keep.
- **What the program takes.** Keys and certificates of the replicas and of the
  metrics API, and the service account token, are **files**, never arguments or
  the source ([helm.md](helm.md)); in a cluster they are Secrets.
- **Storing.** Test keys are made at run time (`tests/testpki.nim`,
  `tools/demo.py`) and not committed; `secrets/` is in `.gitignore`; GitHub
  secret scanning and push protection are on for the repository
  (enforced by GitHub).
- **Access.** Only the owner has admin rights; a maintainer has write rights
  ([../GOVERNANCE.md](../GOVERNANCE.md)). Two-factor authentication is required
  of every contributor by GitHub.
- **Rotation.** A replica certificate is valid for the time the operator chose
  (the documents make 365 days); a replica reads the files when it starts, so a
  new certificate takes a restart ([helm.md](helm.md)). The service account
  token is replaced by the kubelet and read again at every request. A secret
  that leaks (a key in a commit, a token in a log) is revoked first, then
  replaced, then the repository is cleaned; the incident is written in
  [../CHANGELOG.md](../CHANGELOG.md) if it touched a release.

## Findings in dependencies and licences (SCA)

The dependencies are listed in [security.md](security.md#dependencies). There
is no scanner for the Nim libraries that blocks a change; instead
`tools/deps_check.py` runs **every week** (workflow `deps`) and before each
release: it asks the NVD for the CVEs of the pinned zstd and Nim versions (a CVE
or a query that could not be made turns the run red), prints newer upstream
releases, and reminds to read the BearSSL notices by hand (it is pinned by
commit, so there is no version to ask for). Renovate watches the GitHub
Actions and opens a pull request for a new version (the self-hosted Renovate runs every hour; there is no
schedule in `renovate.json` since 2026-12-29).

- **Threshold.** A known vulnerability of **High or Critical** severity (CVSS
  7.0 or more) in a dependency that the released program uses is fixed (by an
  update of the pinned version) within **30 days** of its publication; a
  **Medium** one before the next release; a **Low** one when the dependency is
  next updated. When a fix does not exist, or the code path is not reachable,
  the finding is written in the VEX document ([../vex](../vex)) with the
  reason.
- **Licences.** A dependency must have a licence that lets the project
  distribute it under MIT together with it (MIT, BSD, Apache-2.0, ISC, zlib).
  A copyleft licence on a dependency that is linked into the binary is not
  taken.
- **Before a release** the maintainer reads the security notices of Nim, BearSSL
  and zstd for the pinned versions and the security advisories of the
  repository, and either updates the pin or records the finding in the VEX
  document. A release is not made with a High or Critical finding open. The
  reading is **done by hand**; `deps_check` supplies the CVEs of zstd and Nim.
- **A change to the pins** (a new commit of nim-bearssl, a new zstd, a new Nim)
  is a pull request that names the reason and runs the whole suite.

## Findings in the code (SAST)

No static analysis tool for Nim is run yet ([roadmap.md](roadmap.md)). CodeQL
reads the Python tools only ([codeql.md](codeql.md)). For the program the
compiler's warnings are the check; a change must add no warning
([../CONTRIBUTING.md](../CONTRIBUTING.md)).

- **Threshold** (for when a tool is adopted, and for findings of a review or of
  a report): a **High or Critical** weakness is fixed before the next release
  and within 30 days; a **Medium** one before the following release; a finding
  that is judged a false positive is written down with the reason where the
  tool's suppressions are kept. A release is not made with a High or Critical
  finding open.
- **Automatic evaluation** of every change against a policy for weaknesses is
  **not in place** (no tool); this is on the [roadmap](roadmap.md).
