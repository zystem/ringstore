# Documents

Every page says its kind on the second line. Kinds: **tutorial** (one path
that works), **how-to** (one task), **reference** (complete, dry), **explanation**
(why). The project's start page is [../README.md](../README.md).

| Page | Kind | About |
|---|---|---|
| [deploy.md](deploy.md) | how-to | run it in a cluster with the plain manifest |
| [helm.md](helm.md) | how-to and reference | install with the Helm chart, the values |
| [releasing.md](releasing.md) | how-to | make a release: the image and the chart in `ghcr.io` |
| [static.md](static.md) | how-to | the static musl binary and the image |
| [metrics-api.md](metrics-api.md) | reference, with steps | the `metrics.k8s.io` API, its settings, registering it |
| [bind.md](bind.md) | reference | where the read API listens |
| [agent-mode.md](agent-mode.md) | explanation, with a reference | the planned agent mode: a Prometheus exposition for what Prometheus cannot collect (a design, not built) |
| [read-api.md](read-api.md) | how-to and reference | read the data with a kubeconfig and RBAC (an aggregated API) |
| [readiness.md](readiness.md) | reference, with one how-to | `/readyz` and the probe |
| [format.md](format.md) | reference | the data files |
| [repair.md](repair.md) | explanation, with a wire reference | how replicas fill each other's gaps |
| [lanes.md](lanes.md) | explanation, with a reference | workloads stitched at read time |
| [clock.md](clock.md) | explanation, with a reference | which clock places a sample |
| [architecture.md](architecture.md) | explanation | the parts of the program |
| [fuzzing.md](fuzzing.md) | explanation, with how-to steps | the libFuzzer targets and how CI runs them |
| [scorecard.md](scorecard.md) | reference | the OpenSSF Scorecard workflow, and the checks that stay below 10 on purpose |
| [codeql.md](codeql.md) | reference | CodeQL on the Python tools: what it reads and what it does not |
| [security.md](security.md) | explanation, with requirements | what to expect, the threats, the assurance case |
| [security-policies.md](security-policies.md) | reference | secrets, findings in dependencies and in the code |
| [verifying-releases.md](verifying-releases.md) | how-to | check the signature, the hash and the provenance of a release |
| [supported-versions.md](supported-versions.md) | reference | which versions get fixes |
| [roadmap.md](roadmap.md) | explanation | what the project will and will not do |
| [recommendation-data-audit.md](recommendation-data-audit.md) | explanation | a review of the history data for resource recommendations, with findings |
| [measurements/](measurements/) | record | what was measured, when |
