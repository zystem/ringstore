# Governance

ringstore is a small project run by two maintainers. This file says how it is run, so that a contributor knows what to expect, a user knows what the controls are, and the project can go on if one of the two cannot.

## Members and roles

| Member | Role | Access to sensitive resources |
|---|---|---|
| `zystem` (the owner of the repository) | maintainer: decides, reviews and merges, makes releases, answers security reports, holds the settings of the repository (branch protection, security settings, the Renovate app), the container and chart packages and the badge entry | admin of the repository and of the packages; the CI holds no long-lived secrets of its own (the release uses the token of its run, see [docs/releasing.md](docs/releasing.md)) |
| `Juliesergienko` (collaborator, invited 2026-12-11, write access checked on 2026-12-20) | second maintainer: reviews and merges pull requests, triages and closes issues, makes releases (a tag starts the release workflow) | write access to the repository (the most that a collaborator of a personal repository can have); **not yet** an editor of the badge entry |
| contributors | anyone who sends a pull request or an issue | none |

This is the complete list of members with access to sensitive resources; it is changed in this file when a permission is granted or removed. The second maintainer has write access (`gh api repos/zystem/ringstore/collaborators` on 2026-12-20 lists `Juliesergienko` with push rights). **She has made no commit so far**: nearly all the code is written by the owner, so the bus factor is not claimed (the badge answers it Unmet), while continuity of the tasks below is.

## How the project is run

- **Decisions** are made by the maintainers, in the open: in issues and pull requests, with the reasons in the commit message or in `docs/`. When the two disagree, the owner decides.
- **Contributions** come as pull requests and follow [CONTRIBUTING.md](CONTRIBUTING.md).
- **Escalated permissions** (write access, the right to publish releases or packages, access to the settings) are given only to a person who has contributed accepted changes over time or who is known to the owner, who uses two-factor authentication (GitHub requires it of anyone who contributes code), and who has been reviewed by the owner before the permission is granted. The owner reviews the list of collaborators when a release is made and removes those who are no longer active.
- **Releases** are made by the release workflow from a tag created by a maintainer ([docs/releasing.md](docs/releasing.md)).
- **Review of changes**: every change to `main` is a pull request that the automatic checks must pass (the check `test` is required; see [docs/security.md](docs/security.md)). The maintainers review each other's changes by convention. An approval by a person other than the author is **not** enforced: one author has been the only active one, and the settings of a personal repository can be changed by its owner only; a rule that demands another person's approval would stop the project if that person were away, so either maintainer can merge a change whose checks pass.
- **Security reports** go as in [SECURITY.md](SECURITY.md).

## If one maintainer cannot go on

The project must be able to create and close issues, accept changes and release a version within a week of the loss of either maintainer. What each one needs:

| Task | What it needs | Who can do it |
|---|---|---|
| create and close issues, label and answer | write access | either |
| review and merge a pull request | write access; the checks pass | either |
| make a release | write access to push a tag; the steps in [docs/releasing.md](docs/releasing.md); the workflow publishes with the token of the run | either; the tag is signed with the key of whoever makes it, and the public keys of both maintainers are listed in [docs/allowed_signers](docs/allowed_signers) (see [docs/verifying-releases.md](docs/verifying-releases.md)); no tag has been signed with the second key yet, so its first tag is checked with `git tag -v` before it is relied on |
| update the dependencies | Renovate opens the pull requests for the workflows; the pinned Nim libraries are changed by hand ([docs/security.md](docs/security.md)) | either |
| change the settings, the packages, give or take access | admin | the owner only (a personal repository has no role between write and owner) |
| read private vulnerability reports | admin | the owner only; see [SECURITY.md](SECURITY.md) for what is done when the owner is away |

The CI keeps no secret that a person could lose, the project has no domain name, and the licence (MIT) lets anyone who has the repository carry on. If the **owner** cannot go on, the second maintainer carries on with write access as above; taking over the settings and the packages needs the repository to be transferred or the owner's account to be handed over, and the owner keeps the arrangement for that where the second maintainer can reach it. Moving the project to an organisation with two owners removes this single point ([docs/roadmap.md](docs/roadmap.md)).
