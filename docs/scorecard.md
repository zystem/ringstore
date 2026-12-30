# OpenSSF Scorecard

Kind: reference, with a note on how to read the result. The OpenSSF Best Practices
badge answers say what the project does; Scorecard reads the repository's real state, so its
result cannot be written, only earned.

## What runs

[scorecard.yml](../.github/workflows/scorecard.yml) calls the shared workflow `scorecard.yml` of [zystem/ci](https://github.com/zystem/ci) (pinned by commit hash), which runs `ossf/scorecard-action`, on a push to `main`,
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
| `Branch-Protection` (3) | the protection of `main` is a ruleset (deletion, no force push, a pull request, seven required checks, no bypass, as in the other projects), because the token of the workflow cannot read a classic branch protection and the check was -1 until 2026-12-21. What stays below 10 is the decision on reviews and on "up to date" (see above) and the dismissal of stale reviews, which is a setting to look at |
| `Maintained` | the repository is younger than 90 days; the score rises with time, no change helps |

## Checks that are not a score

| Check | Why |
|---|---|
| `Packaging` (-1) | looks for a GitHub publishing workflow; the release is published by [release.yml](../.github/workflows/release.yml) as an image, a chart and release files, which the check does not recognise. It is not counted in the score |

## Checks that will change, and what changes them

| Check | Now | Why, and what to do |
|---|---|---|
| `Signed-Releases` | 8 | the five releases have signed files but no provenance file (`<file>.intoto.jsonl`); `tools/attach_provenance.py` adds it from the next release (written, **not run** on a release) |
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

**2026-12-21, after moving the protection of `main` from the classic rule to a ruleset** (run 50691487458 by hand): `Branch-Protection` 3, read from the rules (deletion and force push off, administrators bound, pull request and status checks required; warnings: stale review dismissal off, no approvers, no code owners, no last push approval, branches not required to be up to date). No token was needed. The `branch_protection_rule` trigger of the workflow fires on classic rules only, so a change of the ruleset is read by the next push or the weekly run.

**2026-12-24, 16:43 UTC, on `main` (fd30a47), score 7.3**, after the move to the shared workflows of zystem/ci v0.1.2 and to Renovate (read in full, from api.securityscorecards.dev):

| Score | Check |
|---|---|
| 10 | `Dependency-Update-Tool` (Renovate, `renovate.json`), `Security-Policy`, `Dangerous-Workflow`, `Token-Permissions`, `Binary-Artifacts`, `Pinned-Dependencies`, `Vulnerabilities`, `License`, `Fuzzing`, `CI-Tests` |
| 8 | `Signed-Releases`, `SAST` |
| 5 | `CII-Best-Practices` |
| 3 | `Branch-Protection` |
| 0 | `Code-Review`, `Maintained`, `Contributors` |
| -1 | `Packaging` |

`Security-Policy` went from 4 to 10 (the link in SECURITY.md) and `SAST` from 7 to 8. The first Renovate pull request was expected on Monday 2026-12-28; see the run of 2026-12-30 below for what it read after the Renovate pull requests were merged.

**2026-12-30, 18:03 UTC, on `main` (258a6ff), score 7.5** (the run of [scorecard.yml](../.github/workflows/scorecard.yml) after the merge of pull request 83; read in full, from api.securityscorecards.dev):

| Score | Check |
|---|---|
| 10 | `Dependency-Update-Tool`, `Security-Policy`, `Dangerous-Workflow`, `Token-Permissions`, `Binary-Artifacts`, `Pinned-Dependencies`, `Vulnerabilities`, `SAST`, `Fuzzing`, `License`, `CI-Tests` |
| 8 | `Signed-Releases` |
| 5 | `CII-Best-Practices` |
| 3 | `Branch-Protection` |
| 0 | `Code-Review`, `Maintained`, `Contributors` |
| -1 | `Packaging` |

`SAST` went from 8 to 10 ("SAST tool is run on all commits": CodeQL and, since 2026-12-29, the required check `nim-analyzer`, which reads the Nim program). `Fuzzing` stays 10 because [cflite_batch.yml](../.github/workflows/cflite_batch.yml) still calls the ClusterFuzzLite actions (the check looks for them; the real long run is on CiNim, [fuzzing.md](fuzzing.md)). The score of `Dependency-Update-Tool` is 10 with Renovate (`renovate.json`); its pull requests 82, 83 and 89 were merged.

**Not run:** Scorecard after the `.intoto.jsonl` change on a real release.
