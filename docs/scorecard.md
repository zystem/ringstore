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

Nim has no CodeQL, so the `SAST` check looks for something else: it is read on the first run and not assumed.

## What was run

**Not run.** The workflow has been written and its YAML read; no Scorecard result exists yet. The first run
happens on the first push to `main` after it is merged; its result is read in full (every check with its score and
its reason), and each check below 10 is either mended or added to the table above, with the date.
