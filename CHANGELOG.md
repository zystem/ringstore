# Changelog

User-visible changes, newest first. How a release is made: [docs/releasing.md](docs/releasing.md); how to verify one: [docs/verifying-releases.md](docs/verifying-releases.md).

## Unreleased

- **Changed** Nim comes only from zystem/nim-pkg (the rule of 2026-12-31): `tools/ci.py` takes `/opt/nim` out of the `.deb` of the release `nim-2.4.2-r4`, pinned by tag and SHA-256, in place of the mirror image `ghcr.io/zystem/nim-upstream`. The version is **2.4.2** (was 2.4.0), written in one place, `tools/ci.py`; `tools/sbom.py` names the package and its real file checksum; `tools/build_check.py` has `--install-nim`. `gh attestation verify` runs when `gh` is logged in (`GH_TOKEN` is set in `ci.yml` and `release.yml`); otherwise the run prints that it was not checked. This changes the compiler that builds the next release, not any released file. Run on 2027-01-01 on this machine: `tools/ci.py` 16 of 16 programs (also with `--asan` and with `--musl`), `coverage.py` 81.4 % (minimum 80), `repro_check.py` (two builds identical), `build_check.py` 3 of 3, `sbom.py`, a wrong SHA-256 stops the install, `gh attestation verify` on the deb passed. **Not run:** the workflows on GitHub, the release job, aarch64, and Renovate updating `NIM_RELEASE` (a regex manager for it is **not** configured).
- **Changed** [docs/scorecard.md](docs/scorecard.md) has the Scorecard run of 2026-12-30 (score 7.5, `SAST` 10, `Fuzzing` 10) and no longer lists `SAST` as a check that will change. This changes no released file.
- **Changed** `nim-analyzer / nim-analyzer` is a required check of `main` (ruleset, 2026-12-29); [docs/static.md](docs/static.md) describes it and CONTRIBUTING.md lists the required checks again (`fuzz` was missing). This changes no released file.
- **Added** nim-analyzer on every pull request and push to `main` (`.github/workflows/nim-analyzer.yml`, the shared workflow of zystem/ci v0.1.4 with analyser 0.3.1; `tools/analyzer_deps.py` fetches the pinned nim-bearssl). SARIF goes to code scanning, the JUnit XML is kept as an artifact. Run on 2026-12-29 on `src/ringstore.nim` with the same script and image: 0 findings, 15 rule cases passed. Not run: the workflow itself on GitHub, the test code (only the program is analysed), and as a required check (the ruleset is not changed yet).
- **Fixed** seven places that caught an exception and did nothing (found by nim-analyzer, rule NA008): they now write the cause to standard error, count an error or return the documented value (`events.nim`, `peak.nim`, `repair.nim`, `store.nim`, `tls.nim`). The destructor of `TlsClient` no longer wraps `close` in a `try`. `tools/ci.py`: 16 of 16 test programs passed; not run: a real failing disk or socket.
- **Changed** the other shared workflows (DCO, Scorecard, short fuzz run) now use zystem/ci v0.1.4 (pinned by hash).
- **Changed** `renovate.json` has no `schedule` any more (it was "before 6am on monday", copied from a template on 2026-12-24 with no reason written down): the self-hosted Renovate opens its pull requests at once, on its hourly run. This changes no released file. **Not run:** the config validator (`renovate-config-validator` did not start on Node 18) and the first run after the merge.
- **Changed** the long fuzz run is on CiNim (`fuzz-ringstore-weekly`; first run 2026-12-27 passed, as reported by CiNim) in place of Buildbot, which was removed from the cluster on 2026-12-27; `docs/fuzzing.md`, `tools/fuzz.py` and `cflite_batch.yml` name CiNim. This changes no released file. **Not run:** a second weekly run and a run after the cache was wiped.
- **Added** the public key of the second maintainer (`Juliesergienko`) to the new [docs/allowed_signers](docs/allowed_signers) with the principal `*`, so that she can sign a release tag; the `git tag -v` command of [docs/verifying-releases.md](docs/verifying-releases.md) uses that file. **Not run:** a tag signed with this key.
- **Changed** the build tools take Nim from the mirror image `ghcr.io/zystem/nim-upstream` (pinned by the digest of its index, every blob checked), not from nim-lang.org, which answered 522 on 2026-12-25. The SBOM names the image digest in place of the SHA-256 of the archive. Nim stays 2.4.0; no released file changes.
- **Fixed** `syncDir` dropped the result of `fsync` on the folder after a rename, so a table file could be called written, and the window files it replaces deleted, when the rename was not on the disk. It now returns the result: a failed table write returns false (the inputs stay, the span is sealed again later), and a failed sync after a file is moved aside counts a write error. Found by nim-analyzer. Tested for a good folder, a missing one and procfs; **not run:** a real failing disk.
- **Changed** the Scorecard, DCO and short fuzz run of a pull request now call the shared workflows of zystem/ci v0.1.2 (pinned by hash); the ClusterFuzzLite pull request workflow and `tools/dco_check.py` are gone, and the required checks of `main` are `dco / Signed-off-by` and `fuzz / tools/fuzz.py`. `tools/fuzz.py` installs the pinned Nim itself when none is on `PATH`. This changes no released file.
- **Changed** the long fuzz run is on Buildbot through `tools/fuzz.py` (first run 2026-12-21 passed); the twice-a-day schedule of `cflite_batch.yml` is removed, the workflow stays for a run by hand. This changes no released file.
- **Changed** dependency updates use Renovate with the shared preset of zystem/renovatebot (`renovate.json`) in place of Dependabot (`.github/dependabot.yml` is removed). The Nim, zstd and nim-bearssl pins stay with `tools/deps_check.py`. This changes no released file.
- **Added** the OpenSSF Scorecard workflow (`.github/workflows/scorecard.yml`, [docs/scorecard.md](docs/scorecard.md)). This changes no released file.
- **Added** the provenance of the binary and of the chart as release files (`<file>.intoto.jsonl`, `tools/attach_provenance.py`): the next release has 11 assets, not 9. This changes the release, no program file.
- **Added** CodeQL analysis of the Python tools (`.github/workflows/codeql.yml`, [docs/codeql.md](docs/codeql.md)). The program in Nim is not covered. This changes no released file.

## 0.3.6 - 2026-12-19

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.3.5 (unchanged). `tools/deps_check.py` was run on 2026-12-19: no CVE in the NVD for zstd 1.5.7 or Nim 2.4.0 (newer releases exist: zstd 1.6.0, Nim 2.4.4); the notices of nim-bearssl were last read by hand on 2026-12-13 and **not read again** on 2026-12-19.

- **Fixed** a peer's repair answer with an empty compressed payload made the reader raise `IndexDefect`, which no reader catches: it is now refused as a bad answer (`ValueError`). Found by the new fuzz target `fuzz_peer`.
- **Fixed** a kubelet line with a number of more than 19 digits, or an exponent of more than 5 digits, overflowed Nim's float parser; such a line is now not trusted and dropped (no kubelet writes one). Found by `fuzz_kubelet` with the `undefined` sanitizer.
- **Added** four more libFuzzer targets (the kubelet text, the label selector, the path of a request, a peer's repair answer) beside the block codec ([docs/fuzzing.md](docs/fuzzing.md)).
- **Added** coverage-guided fuzzing with ClusterFuzzLite in CI: a libFuzzer target for the block codec (`fuzz/fuzz_codec.nim`, built by `tools/fuzz.py`), a short run on a pull request and an hour-long run twice a day ([docs/fuzzing.md](docs/fuzzing.md)). This changes no released file.

## 0.3.5 - 2026-12-17

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.3.4 (unchanged). `tools/deps_check.py` was run on 2026-12-17: no CVE in the NVD for zstd 1.5.7 or Nim 2.4.0 (newer releases exist: zstd 1.6.0, Nim 2.4.4); the notices of nim-bearssl were last read by hand on 2026-12-13 and **not read again** on 2026-12-17.

- **Added** two fields of the stats line: `repair_filled_kinds` (the slots repair filled, by kind of series) and `rate_repeated` (how many times the kubelet showed the same observation again, which leaves a rate slot empty). They show where the gaps that repair fills come from ([docs/repair.md](docs/repair.md)).

## 0.3.4 - 2026-12-16

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.3.3 (unchanged). `tools/deps_check.py` was run on 2026-12-16: no CVE in the NVD for zstd 1.5.7 or Nim 2.4.0; the notices of nim-bearssl were last read by hand on 2026-12-13 and **not read again** on 2026-12-16.

- **Changed** the replica port is served by 3 threads (`--workers`, 1 to 16) instead of one, and `--ready-port=PORT` is a listener of its own on `127.0.0.1` for `/healthz` and `/readyz` with a thread of its own. Before, one connection at a time was served, so `/readyz` and the reads could wait behind a long request of a peer. The chart sets `--ready-port=8445`, the probe uses it, and the container has a port `ready` (8445). `api.port` must not be 8445.

- **Fixed** a corrupt compressed block (a file, or a reply of a peer) whose running sums left the range of a 64-bit integer raised `OverflowDefect`, which the readers do not catch; it is now refused as a bad block (`ValueError`). Found by a fuzz target of the block codec (`fuzz/fuzz_codec.nim`, libFuzzer through clang); the input is a regression test.

## 0.3.3 - 2026-12-14

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.3.2 (unchanged). `tools/deps_check.py` was run on 2026-12-14: no CVE in the NVD for zstd 1.5.7 or Nim 2.4.0; the notices of nim-bearssl were last read by hand on 2026-12-13 and **not read again** on 2026-12-14. The program is the same as in 0.3.2; only the chart changes.

- **Changed** the chart: the readiness probe has `timeoutSeconds: 5` (the new value `readinessProbe.timeoutSeconds`) instead of the Kubernetes default of 1 s. The probe is `ringstore ready`, and the port of a replica serves one connection at a time, so `/readyz` can wait behind a repair request of a peer (a request can last longer than 1 s), so with the default of 1 s the probe can time out and a replica can leave the endpoints for a while. The queue itself is not removed ([docs/readiness.md](docs/readiness.md)).

## 0.3.2 - 2026-12-14

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.3.1 (unchanged). `tools/deps_check.py` was run on 2026-12-14: no CVE in the NVD for zstd 1.5.7 or Nim 2.4.0; the notices of nim-bearssl were last read by hand on 2026-12-13 and **not read again** on 2026-12-14.

- **Added** to the `stats` line the rise of the memory peak by phase, in KiB, the largest since the start: `peak_round_kib` (one scrape of every node), `peak_window_kib` (writing the head window), `peak_seal_kib` (sealing spans, after a flush or after a repair), `peak_scrub_kib` (checking files), `peak_repair_plan_kib` (asking the peers, the events repair), `peak_repair_work_kib` (repairing one unit). Each is the rise of `VmHWM` above the size of the process when the phase began; the whole process counts, so another thread that allocates at the same time is in the number. A phase inside another counts for both. `hwm_kib` is still the peak of the whole run. When `/proc/self/clear_refs` cannot be written the fields say `-1`. Measures the memory work of [docs/measurements/2026-12-14-seal-memory.md](docs/measurements/2026-12-14-seal-memory.md) in a cluster.

- **Changed** the memory of writing a window file and of sealing a span: the index and the keys of a file in the making are written to side files (`*.tmp.i`, `*.tmp.k`) and copied in at the end instead of being kept in memory, a scrub no longer builds a list of every key of a file, and the key buffer of an open file is 1 KiB instead of 4 KiB. On a development machine with 7 200 series the rise of the memory peak at the first window falls from about 2 000 to 480 KiB and at the seal of a span from 744 to 240 KiB ([docs/measurements/2026-12-14-seal-memory.md](docs/measurements/2026-12-14-seal-memory.md)); in a cluster the peak rose by more at the first seal than this build showed before, so that is **not yet read there**. The files on disk are the same format. A store now removes the leftovers `*.tmp`, `*.tmp.i` and `*.tmp.k` of a crash when it opens (the `*.tmp` of a crash were left before).

## 0.3.1 - 2026-12-14

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.3.0 (unchanged; read against their notices on 2026-12-13).

- **Changed** the repair: a call that ends because the step has no time left, or a request to a peer that is cut off by the deadline of the step, is no longer counted in `repair_errors` and is no longer logged as `repair: ...: no time left in this step` or `BearSSL error 31`; it is counted in the new `repair_deferred` (and `repair_timeouts` for the cut-off requests), and the pass goes on in the next step. New stats field `repair_req_ms_max`, the longest request to a peer. Before, such calls filled the log and made `repair_errors` grow without any fault ([docs/repair.md](docs/repair.md)).

- **Changed** the first list of the pods (the events log) is read in pages of 2 pods instead of 20, which lowers the memory peak of a replica at the start by about 4.5 MiB (10.9 to 6.4 MiB against a cluster of 148 containers, run from one machine: [docs/measurements/2026-12-14-pod-list-memory.md](docs/measurements/2026-12-14-pod-list-memory.md)). The cost is more requests at the start and after an expired watch.

## 0.3.0 - 2026-12-14

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.2.1 (unchanged; read against their notices on 2026-12-13). **Upgrading from 0.2.x breaks values files that set `config.signals` or `events.enabled`:** remove them (see the first entry).

- **Removed** the switches `--signals` (chart `config.signals`) and `--events` (chart `events.enabled`): every signal (`crate`, `start`, `throttle`, `memkinds`, `diskio`, `psi`) and the log of terminations are always on, because the readers of the data (kubik) need them. A replica started with `--signals` or `--events` stops with a message; the chart refuses the old values `config.signals` and `events.enabled`, so remove them from your values. The ClusterRole always has `watch` on pods. **Cost:** one more request per node to `/metrics/cadvisor`, about 14 series per container instead of 5, and the pod watch (its first list is the peak of memory, 8.7 MiB on a cluster of 148 containers, [docs/measurements/2026-12-14-admin-home.md](docs/measurements/2026-12-14-admin-home.md)); `--event-retention` stays.

## 0.2.1 - 2026-12-14

No publicly known vulnerability is fixed in this release. The pinned dependencies are those of 0.2.0 (unchanged; read against their notices on 2026-12-13).

- **Fixed** a certificate chain: a replica sent only the first certificate of `tls.crt`, so an identity from an intermediate CA (the usual output of cert-manager with an intermediate issuer) was refused by the other side with `TLS write failed, BearSSL error 62` (`X509_NOT_TRUSTED`). It now sends the whole chain, up to 4 certificates, own certificate first. `ca.pem` is still one trust anchor: its first certificate.
- **Added** to the chart: `tls.certManager.enabled` makes a cert-manager `Certificate` (the name `ringstore`, server and client use, ECDSA P-256, 1 year, renewed 30 days before the end) and uses its Secret; `tls.caKey` names the key of the CA in a Secret (`ca.crt` for cert-manager's); `statefulSetAnnotations`. A renewed certificate is still read when a replica starts: restart the replicas after a renewal ([docs/helm.md](docs/helm.md)).
- **Changed** the chart's default `persistence.size` from `1Gi` to `1536Mi` (1.5 GiB). A claim that exists keeps its size.

## 0.2.0 - 2026-12-13

- **Changed** the default of `--raw-retention` (chart `config.rawRetention`) from 7 to 14 days (`1209600`), so that a 14-day p95 of `crate` can be read from level 0. The disk for the raw data doubles, and the chart's default volume (`1Gi`, or `512Mi` for an `emptyDir`) is not sized for it on a large cluster: size it for the number of series ([docs/helm.md](docs/helm.md)). Set `config.rawRetention=604800` to keep 7 days.
- **Added** the log of terminations (`--events`, chart `events.enabled`, off by default): a watch on the pods writes why a container was restarted (`OOMKilled`, `Error`, `Completed`, ...) or a pod evicted, with the exit code, the working set before the kill, the memory limit and request, the QoS class and the node. Records of the same pod, container, reason and exit code within one hour are folded into one with a count; a count that jumped by more than one is kept as `missed`. Kept `--event-retention` seconds (365 days) in files of their own, repaired between replicas by the day. Read as `events` of the read group (`kind`, `reason`, `namespace`, `from`, `to`). With events on, the ClusterRole also gets `watch` on pods. The cost of the watch is not measured yet ([docs/read-api.md](docs/read-api.md), [docs/format.md](docs/format.md)).
- **Added** the signal `start` (`--signals=start`, chart `config.signals`, off by default): `cstart`, the start time of every container in unix seconds, from the line `container_start_time_seconds` of the answer already read (no new request). A new value is a restart; on a coarse level `min` below `max` marks a restart in the window. The number of restarts is not kept ([docs/read-api.md](docs/read-api.md)). The cost is not measured yet.
- **Added** the signals `memkinds` (`crss`, `ccache`, `cfail`), `psi` (`cpsic`, `cpsim`, `cpsimf`, `cpsii`) and `diskio` (`crd`, `cwr`, the sum over the devices of a container), each behind its own value of `--signals` / `config.signals`, off by default, from the same one request per node to `/metrics/cadvisor` as `throttle`. `psi` gives no series where the kernel or kubelet does not send pressure; there is no disk series of a node. The cost is not measured yet ([docs/read-api.md](docs/read-api.md)).
- **Added** the signal `throttle` (`--signals=throttle`, chart `config.signals`, off by default): for every container `cthr`, the share of CFS periods in which it was throttled (0..1), and `cthrs`, seconds throttled per second, from `/metrics/cadvisor` (a second request per node each round). No slot for a first value, a restart, a long gap, or a container with no period (idle, or no CPU limit). A failed cadvisor request does not stop the resource series. The cost is not measured yet ([docs/read-api.md](docs/read-api.md)).
- **Added** the signal `crate` (`--signals=crate`, chart `config.signals`, off by default): the CPU of every container in cores, from the increase of the counter over the increase of the kubelet's timestamp; no rate for a first value, a repeated observation, a restart or a long gap. Its peak per window (`agg=max`) is kept on the coarse levels ([docs/read-api.md](docs/read-api.md)). It adds one series per container; the cost is not measured yet.

- **Added** the count of occupied slots in every coarse window: `ranges?...&agg=count` (level 1 and above; level 0 and a file written before the count answer nothing, so "unknown" differs from "zero"). **Fixed** the avg of the third level and above: it is weighted by the counts (a window with 1 of 3 slots no longer weighs as much as one with 3 of 3). A count is a number of occupied scrape slots, not of fresh kubelet observations. Files written before this change are read as before.

- **Added** `series?level=&from=&to=` (both `GET /v1/series` and the `series` resource of the read group): a series whose raw files have expired is found on a coarser level. Without parameters the answer is unchanged.

## 0.1.1 - 2026-12-11

No publicly known vulnerability is fixed in it. The two parser faults and the buffer over-read below were found by the new fuzz tests and sanitizers, not reported by anyone. What it holds:

- **Added** `--api-read`: the read API also as the aggregated group `ringstore.zystem.io/v1alpha1` on `--api-port`, so that a kubeconfig and an RBAC role are enough to read (`series`, `ranges`, `workloads`, `nodes`, the verb `list`); chart values `api.read.enabled` and `api.read.apiService.create`, and a reader ClusterRole ([docs/read-api.md](docs/read-api.md)).
- **Fixed** the kubelet text parser: a line cut inside its labels or before its value read out of range, and a timestamp too big for an integer raised an unhandled `ValueError` (found by the new fuzz tests).
- **Fixed** a read one byte past a buffer when the keys and the magic of a data file were turned into strings (`store.nim`; found by AddressSanitizer), and the TLS state of every client, which was never freed.
- **Added** checks in CI: strict warnings and style as errors, fuzz tests, sanitizers, statement coverage of at least 80%, a reproducible-build check, a weekly check of the pinned dependencies against the NVD. The build honours `CC`, `CFLAGS` and `LDFLAGS`.

## 0.1.0 - 2026-12-11

The first release. No publicly known vulnerability is fixed in it. What it holds, newest first:

- **Added** the policies and the release machinery: keyless signing of the image, the chart and the files, an SBOM, a VEX document, build provenance (#14); governance, the security policy, DCO, the threat model and the assurance case (#13).

- **Added** a README, an index of the documents, `tools/demo.py` (a try-it without a cluster), `tools/docs_check.py`, and a release workflow that publishes the image and the chart to ghcr.io on a tag (#12).
- **Added** a Helm chart `deploy/helm/ringstore` with a values schema (#11).
- **Added** pod labels for `?labelSelector=` of the metrics API, kept in memory only when the API is on (#10).
- **Added** the `metrics.k8s.io/v1beta1` API for `kubectl top` and the HPA: `--api-port`, `--api-client-ca`, `--api-cert`, `--api-key`, `--api-allowed-names`, `--api-max-age` (#9).
- **Added** a static musl build and a `FROM scratch` image; **faster repair** of big units, with `--api` unchanged (#8). A replica with the new repair batch needs a peer of the same version.
- **Added** `--bind=IPV4` for the read API (#7).
- **Added** a clock check against the cluster (`--max-clock-skew`) (#6).
- **Added** readiness (`/readyz`, `ringstore ready`) (#5).
- **Changed** the data files to format 2 (#4).
- **Added** lanes: workloads stitched at read time (#3).
- **Added** CI (#2) and replica repair (#1).
