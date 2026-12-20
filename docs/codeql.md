# CodeQL

Kind: reference. What static analysis runs, on which files, and what it does not cover.

## What runs

[codeql.yml](../.github/workflows/codeql.yml) runs GitHub's CodeQL (the `github/codeql-action` steps, pinned by
commit hash) on every pull request, on a push to `main`, every Wednesday at 05:17 UTC (new queries appear without
a change of the code), and by hand. The query suite is `security-and-quality`. The result goes to code scanning
(the Security tab). The job has the least permissions it needs: `contents: read` and `actions: read`, and
`security-events: write` for the upload.

| Setting | Value |
|---|---|
| Language | `python` (build mode `none`) |
| Files | `tools/` only ([codeql-config.yml](../.github/codeql/codeql-config.yml)) |
| A required check of `main` | no |

## What it does not cover

- **The program.** `src/` is Nim and `rstls.c` is C written for the Nim build; CodeQL reads neither here. For
  them the compiler's warnings are still the only check ([security-policies.md](security-policies.md)). This
  workflow does not make the badge criterion on automatic checks of every change true for them.
- **The workflows.** CodeQL can also read GitHub Actions files (`actions`); it is not switched on.

## A finding

A finding is mended in the code. It is not dismissed to get green; a dismissal needs its reason written in code
scanning, and the threshold of [security-policies.md](security-policies.md) applies.

## What was run

- **2026-12-20, on `main` after the merge of the workflow (run 50643949077):** success, four open alerts, none
  of them a security weakness: one `py/file-not-closed` (warning, `tools/measure.py`) and three
  `py/unused-import` (notes, `tools/build_check.py`, `tools/coverage.py`, `tools/repro_check.py`). All four are
  mended in the code (a `with` block; the imports removed), not dismissed.
- **Not run:** the check that code scanning shows no open alert after that change: it happens when the change is
  merged.
