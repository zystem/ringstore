# Security: what to expect, the threats, and why we think it holds

Kind: explanation (with the requirements and the assurance case). Reporting
a problem: [../SECURITY.md](../SECURITY.md). What was and was not run is at
the end.

## What the user can expect

ringstore reads the CPU and memory use of nodes and containers and answers
for them. It is **not** an access-control system and holds no secret of the
applications.

- **Who can read the data.** Only a client with a certificate from the CA given in `--tls-ca`, on `--listen` (the read API and the repair calls). The `metrics.k8s.io` API on `--api-port` answers only a client whose certificate comes from `--api-client-ca` and whose common name is in `--api-allowed-names` (default `front-proxy-client`, the aggregator). Nothing is served without TLS; `/healthz` and `/readyz` are on the same mTLS port. With `--api-read` the same data can also be read through the API server as the group `ringstore.zystem.io` ([read-api.md](read-api.md)): there the API server authenticates the reader (their kubeconfig) and authorizes them (RBAC, the verb `list`), and the replica checks only that the call comes from the aggregator, as for the metrics API; the role grants every namespace and pod name at once.
- **What it sends out.** Requests to the API server (nodes, pods, the kubelet's `/metrics/resource` through the node proxy) with the service account token, and repair requests to its peers over mTLS. Nothing else; no telemetry.
- **What it needs in the cluster.** `get`, `list` on `nodes`, `get` on `nodes/proxy`, `list` on `pods` (the ClusterRole of the chart). Listing pods in every namespace and reading the node proxy are strong rights: grant them to the service account of ringstore only.
- **What it stores.** Series keys (node, namespace, pod, container names), values, and the owner (kind and name) of each pod, in files under `--data`. Pod names are visible to anyone who can read the data: the read API is not for tenants who must not see each other's pods.
- **What it does not protect against.** A person who can read the data directory or the Pod's memory; a cluster administrator; a compromised API server (the replica trusts what it returns, checked only for form).
- **Integrity of the data.** Files carry checksums; a file that does not verify is moved aside (`.bad`) and refilled by repair. Replicas do not vote: a wrong value on one replica is not corrected from the others (repair fills only empty slots, [repair.md](repair.md)).

## Threat model

| Threat | Where | What is done |
|---|---|---|
| An unauthenticated client reads or probes the data | read API, metrics API | mTLS with a CA of its own for each port; a client certificate whose name is not allowed gets 403 on the metrics API |
| A malicious request crashes or exhausts the server | the HTTP parser of `server.nim` | a header limit of 8192 bytes, a request line and a path parsed by hand and refused when malformed, each worker of the read API takes one connection at a time (`--workers`, 3 by default), no request body is read |
| A hostile answer of the API server or a kubelet | the scrape loop | the text of `/metrics/resource` is parsed line by line and what is not a number is dropped; JSON of the pod list is read in pages of 10; a value that goes back, a stale time or a clock that differs by more than `--max-clock-skew` is not stored ([clock.md](clock.md)) |
| A hostile peer in repair | repair client | the peer needs a certificate with the name `ringstore` from the same CA; what it sends is checked for form, and only empty slots are filled |
| A weak or wrong TLS setup | `rstls.c`, BearSSL | TLS 1.2 and 1.3 only (BearSSL); the server certificate of the API server is verified against `--ca` with the name `--server-name`; a peer is verified against `--tls-ca` with `--peer-server-name` |
| A leaked token | the service account token | read from a file at every request and sent only as the `Authorization` header; a missing, empty or multi-line token is an error and is never sent (`tests/t_http.nim`); the ClusterRole is narrow |
| Memory or file corruption | the process | the program is written in Nim with ORC; unsafe code is the C of BearSSL and zstd, whose sources are pinned |
| A bad dependency | BearSSL (a fork, a commit pinned in `ringstore.nimble`), zstd 1.5.7 (SHA-256 pinned in `tools/fetch_zstd.py`), Nim 2.4.2 (nim-pkg release tag and SHA-256 pinned in `tools/ci.py`), GitHub Actions (pinned by commit) | see "Dependencies" |

## Assurance case

The claim: **only the intended clients can read the data, a request cannot make the replica do more than answer it, and a damaged or wrong input is dropped rather than stored.**

1. *Access.* Both listeners start TLS before they read anything of a request (`tls.nim`, `server.nim`); a handshake without a certificate from the right CA fails inside BearSSL. The metrics API compares the common name with the allowed list before it reads the path (`handleApi`). Tests: `tests/t_server.nim` (a client without a certificate is refused, a client with a certificate from another CA is refused, the client refuses a server name the certificate does not carry), `tests/t_metricsapi.nim` (a name that is not allowed gets 403, a certificate of another CA is refused).
2. *The requests.* The request reader has fixed limits (`MaxHeader`), the paths are matched against a fixed list, and a selector that does not parse is a 400 (`selector.nim`, `tests/t_selector.nim`; `tests/t_http.nim`).
3. *The inputs.* The metrics text and the JSON are parsed to the values the program needs and nothing more is kept (`prom.nim`); a value is stored only if its time and the clock are plausible (`tests/t_clock.nim`, `tests/t_core.nim`). The repair requests are parsed with fixed forms and limits (`tests/t_repair.nim`).
4. *The data on disk.* Files are written once and renamed into place, with checksums that are checked when a file is read (`tests/t_core.nim`: CRC-32C and corrupt input; `tests/t_repair.nim`: a corrupt segment is moved aside and filled again from the peer, a segment that cannot be read is never replaced by a patch).
5. *The pod.* The chart runs it as user 65532 on a read-only root, no capabilities, an image with one file ([helm.md](helm.md)).

What checks it, and where it is weak (not hidden):

- **Warnings and style are errors.** `tools/ci.py` builds every program with `--styleCheck:error` and 29 compiler warnings as errors (the list is `STRICT_WARNINGS`); `tools/build_check.py` checks that every name in it is one the compiler knows.
- **Coverage-guided fuzzing** of the block codec with libFuzzer, on a pull request and twice a day ([fuzzing.md](fuzzing.md)).
- **Fuzz tests** (`tests/t_fuzz.nim`, part of every run): the kubelet text parser, the label selector, the request path and the compressed block of a file get 20 000 random or changed inputs each, from a fixed seed, and may raise only the error they document. They found two faults on their first run (2026-12-11), both fixed with a regression test in `tests/t_core.nim`: a line cut inside its labels read out of range, and a timestamp too big for an integer raised an unhandled `ValueError`. They are not coverage-guided fuzzing (no libFuzzer or AFL), so they find what random changes find; the HTTP request reader is not fuzzed yet.
- **Sanitizers** (`python3 -I tools/ci.py --asan`, CI job `asan`): every test program built with AddressSanitizer, UndefinedBehaviorSanitizer and LeakSanitizer, leaks as errors. The first run (2026-12-11) found a read one byte past a buffer (a `cast[string]` of a slice of a `seq[byte]`, in `store.nim`, twice) and a leak of the TLS state of every client (it was never freed; `tls.nim` now has a destructor and `rstls.c` a `rs_tls_free`). Both are fixed; the 10 programs pass. The sanitizers run the tests, not the long-running process in a cluster. The check of `vm.mmap_rnd_bits` (an ASan crash at start with a high value) could not be made on the machine of that run (the file is readable by root only), so a start that crashes would show as a failure.
- **Coverage** (`python3 -I tools/coverage.py`, CI job `coverage`): 83.7% of the executable lines of `src/` (2 712 of 3 241) are run by the tests (2026-12-11; gcov on the C that Nim writes, mapped back to the `.nim` lines). The main program `src/ringstore.nim`, the scrape loop, is at 13%: it is exercised in a cluster, not by the tests; the other modules are at 70% to 100%. The job fails under 80%.
- **Reproducible build** (`tools/repro_check.py`, CI job `repro`): the static binary built twice in different directories has the same SHA-256 (2026-12-11).
- **No static analysis tool** for Nim is run: none is known that works on Nim code (CodeQL runs on the Python tools only, [codeql.md](codeql.md)); the compiler's warnings are the check. A change to add one for the C file `rstls.c` is on the [roadmap](roadmap.md).

## Secure design principles

Least privilege (a narrow ClusterRole, a pod with no capabilities, a read-only root); a small attack surface (two listeners, a few paths, no body); fail closed (a handshake or a name that does not fit is refused, a clock off by too much stores nothing); defence in depth (mTLS plus a name check, checksums plus repair); keep it simple (no database, no leader, no plug-ins). The memory-unsafe parts are the two C libraries listed above, built from pinned sources.

## Cryptography

TLS with BearSSL (a fork with TLS 1.3, pinned to a commit). The program supports TLS 1.2 and 1.3 and offers no other protocol; it does not choose algorithms itself, so it has **no algorithm agility of its own**: a change of suites is a change of the BearSSL configuration in `rstls.c`. Keys and certificates are files (a Secret in a cluster), never in the source or an argument (`--tls-key=FILE`). The program stores no password.

## Dependencies

| Dependency | How it is pinned | How it is watched |
|---|---|---|
| Nim 2.4.2 | the `.deb` of the nim-pkg release `nim-2.4.2-r4`: tag and SHA-256 in `tools/ci.py`, attestation checked with `gh attestation verify` when `gh` is logged in | by hand, when a release of Nim is made; the Nim security notices |
| nim-bearssl (fork) and BearSSL | a commit in `ringstore.nimble` | by hand, at each release; the fork's own history |
| zstd 1.5.7 | SHA-256 in `tools/fetch_zstd.py` | by hand, at each release; the zstd release notes |
| GitHub Actions | a commit SHA in the workflows | Renovate (`renovate.json`, the shared preset of zystem/renovatebot) |

There is no scanner for the Nim libraries: this is checked by hand before each release, by the rules of [security-policies.md](security-policies.md) (not run yet; there has been no release).

## Tests

A change of major functionality adds tests for it to the automatic suite, and a pull request without them is asked to add them ([../CONTRIBUTING.md](../CONTRIBUTING.md)). The suite runs on every pull request and writes JUnit XML. Statement coverage is measured and must stay at 80% or more (above).

## What was run

**2026-12-11:** `python3 -I tools/ci.py` (10 of 10 programs, with the strict flags and `t_fuzz`), `python3 -I tools/ci.py --asan` (10 of 10 under AddressSanitizer, UndefinedBehaviorSanitizer and LeakSanitizer), `python3 -I tools/coverage.py` (83.7%), `python3 -I tools/repro_check.py` (identical) and `python3 -I tools/deps_check.py` (no CVE in the NVD for zstd 1.5.7 or Nim 2.4.0) on one developer machine (Ubuntu 24.04, gcc 13.3). A real aggregator and a real client certificate were used once, on one cluster ([metrics-api.md](metrics-api.md)). **Not run:** the CI jobs `asan`, `coverage`, `repro` and `deps` on GitHub; coverage-guided fuzzing; a fuzz test of the HTTP request reader; the sanitizers on the process in a cluster.
