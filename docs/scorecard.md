# OpenSSF Scorecard

Kind: reference, with a note on how to read the result. The OpenSSF Best Practices
badge answers say what the project does; Scorecard reads the repository's real state, so its
result cannot be written, only earned.

## What runs

[scorecard.yml](../.github/workflows/scorecard.yml) runs `ossf/scorecard-action` (pinned by commit hash) on a push to `main`,
when a branch protection rule changes, every Tuesday at 04:43 UTC, and by hand (`workflow_dispatch`). The job has the
least permissions it needs: `contents: read` and `actions: read`, `security-events: write` for the upload to code
scanning, `id-token: write` to publish the result. `publish_results: true` publishes the result to the OpenSSF
(api.securityscorecards.dev); the SARIF file is kept as a build artifact for 30 days and goes to code scanning.

## Checks that stay below 10 on purpose

These are decisions, not omissions; the score is not raised by a trick.

| Check | Why |
|---|---|
| `Code-Review` | one active author: a required approval would block every merge (`OSPS-QA-07.01` is answered Unmet) |
| `Branch-Protection`, the review part | the same decision; "require branches to be up to date" is also off, so that a merge does not need a rebase after each merge |
| `Contributors` | the check counts organisations whose people committed; one person wrote the code, and nothing here changes that. The second maintainer has write access ([GOVERNANCE.md](../GOVERNANCE.md)) and has made no commit |
| `Maintained` | the repository is younger than 90 days; the score rises with time, no change helps |

## Checks that are not a score

| Check | Why |
|---|---|
| `Packaging` (-1) | looks for a GitHub publishing workflow; the release is published by [release.yml](../.github/workflows/release.yml) as an image, a chart and release files, which the check does not recognise. It is not counted in the score |
| `Branch-Protection` (-1) | the check could not read the classic branch protection of `main`: the token of the workflow has no right to. A token with that right would be a secret of the repository; it is **not set up**, and the real score of this check is unknown until it is |

## Checks that will change, and what changes them

| Check | Now | Why, and what to do |
|---|---|---|
| `Security-Policy` | 4 | "no linked content found": [SECURITY.md](../SECURITY.md) now links the private reporting form of the repository |
| `Signed-Releases` | 8 | the five releases have signed files but no provenance file (`<file>.intoto.jsonl`); `tools/attach_provenance.py` adds it from the next release (written, **not run** on a release) |
| `SAST` | 7 | CodeQL ([codeql.md](codeql.md)) found, but only 4 of the last 30 commits were checked; it runs on every pull request and push, so the share rises with new commits. It reads the Python tools only, not the Nim program |
| `CII-Best-Practices` | 5 | the badge is Passing; Silver is blocked by `bus_factor`, `crypto_algorithm_agility` and `test_invocation` ([the badge](https://www.bestpractices.dev/projects/17991)) |

## What was run

**2026-12-20, 21:14 UTC, on `main` (22c2d85), score 7.3.** Read in full, from api.securityscorecards.dev:

| Score | Check |
|---|---|
| 10 | `Dependency-Update-Tool`, `Dangerous-Workflow`, `Token-Permissions`, `Binary-Artifacts`, `Pinned-Dependencies`, `Vulnerabilities`, `License`, `Fuzzing`, `CI-Tests` |
| 8 | `Signed-Releases` |
| 7 | `SAST` |
| 5 | `CII-Best-Practices` |
| 4 | `Security-Policy` |
| 0 | `Code-Review`, `Maintained`, `Contributors` |
| -1 | `Packaging`, `Branch-Protection` |

**Not run:** Scorecard after the changes of this page; the `Branch-Protection` check with a token that can read the rules.
