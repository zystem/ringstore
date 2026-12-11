# Contributing

- **Bugs and ideas**: open an issue. **Security problems**: not in an issue; see [SECURITY.md](SECURITY.md).
- **Build and test**: `python3 -I tools/ci.py --install-nim build/nim` builds the binary and every `tests/t_*.nim` and runs them; the verdict comes from the JUnit XML each test writes ([docs/static.md](docs/static.md) for the static build; [docs/helm.md](docs/helm.md) and `python3 -I tools/helm_check.py` for the chart; `python3 -I tools/docs_check.py` for the documents). A new developer needs `python3`, `git` and a network: the tool fetches Nim 2.4.0 (checked against a pinned SHA-256) and BearSSL.
- **Coding standard**: the [Nim style guide](https://nim-lang.org/docs/nep1.html) (two-space indent, `camelCase` for procedures and variables, `PascalCase` for types), the style of the code around the change. The compiler builds without hints, and a change must add no new compiler warning. **What is enforced automatically**: the build and every test, on every pull request (`.github/workflows/ci.yml`). A style linter is not run yet: the project has no FLOSS tool for Nim's style that it enforces (not run).
- **Tests**: a change of behaviour comes with a test that fails without it (`tests/t_*.nim`, `std/unittest`, results as JUnit XML). A fix of a bug comes with a regression test. The policy is in [docs/security.md](docs/security.md#tests).
- **Documents**: one kind of page (tutorial, how-to, reference, explanation), a command with what it prints, what was and was not run, and a test that keeps the pages equal to the program (`tools/docs_check.py`). A new option or message needs its line in its page in the same change.
- **Secrets and findings**: [docs/security-policies.md](docs/security-policies.md).
- **Cryptography**: no primitive of our own; TLS is BearSSL ([docs/security.md](docs/security.md)).
- **Commits**: a short subject saying what changed and why; [CHANGELOG.md](CHANGELOG.md) is kept for user-visible changes. A pull request is a small change that does one thing.
- **Conduct**: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). **Governance and roles**: [GOVERNANCE.md](GOVERNANCE.md). **Roadmap**: [docs/roadmap.md](docs/roadmap.md).
- **Sign-off (DCO)**: every commit carries a `Signed-off-by: Name <email>` line (`git commit -s`), which says that you have the right to submit the work under the project's license, as in [DCO.md](DCO.md). `.github/workflows/dco.yml` checks every commit of a pull request (bots are exempt); a commit without the line fails it.
- **License**: by contributing you agree that your work is under the MIT license of the project.

## When and how the tests run

- **By you, before a pull request**: `python3 -I tools/ci.py` (and `tools/helm_check.py`, `tools/docs_check.py --demo` when you touched the chart or the documents).
- **Automatically**: on every push to `main` and every pull request, `ci.yml` runs `test` (build and every test program, a **required** check), `static` (the same against musl), `chart` and `docs` (not required). A tag `vX.Y.Z` runs the tests again and then publishes ([docs/releasing.md](docs/releasing.md)). The tests of the program are never run again to make them pass.
