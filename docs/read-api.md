# Reading the data with a kubeconfig and RBAC

Kind: how-to (the steps) and reference (the resources). The read API of the
replica port (`--listen`, [bind.md](bind.md)) needs a client certificate from
the CA of the replicas. This page is the other door: the same answers as an
aggregated Kubernetes API, so that **the API server** authenticates the reader
with their kubeconfig and authorizes them with RBAC. Off unless `--api-read`
is given.

## How it works

The metrics API ([metrics-api.md](metrics-api.md)) already sits behind the
aggregator. With `--api-read` the same listener, on `--api-port`, also serves a
second group, **`ringstore.zystem.io/v1alpha1`**. A reader calls the API
server with their own credentials; the API server checks, before it passes the
request on, that they may `list` the resource; then it calls the replica with
the certificate of the front proxy, which the replica checks as for the
metrics API (the CA `--api-client-ca`, the names `--api-allowed-names`). The
replica itself does no check of the reader: the RBAC decision is the API
server's. A reader with no role gets `Forbidden` from the API server, and the
replica never sees the request.

| Resource | `GET` | Answers | Parameters |
|---|---|---|---|
| `series` | `/apis/ringstore.zystem.io/v1alpha1/series` | the keys of the series, one per line, fields by tab (`ccpu\tnode\tnamespace\tpod\tcontainer`) | `level` (0 by default), `from`, `to` (unix seconds; no bound by default) |
| `ranges` | `.../ranges?key=K` | `UNIX_SECONDS VALUE` lines | `key` (required, fields by tab), `from`, `to`, `level` (0 to 9), `agg` (`last`, `min`, `max`, `avg`, `count`) |
| `workloads` | `.../workloads?namespace=&kind=&name=&metric=` | the lanes of a workload ([lanes.md](lanes.md)) | the four named (required); `container`, `from`, `to`, `level`, `agg`, `grace` |
| `nodes` | `.../nodes?node=&metric=` | the lanes of the pods of a node, or the node's own series | `node` and `metric` (required); the same optional ones |
| `events` | `.../events` | the terminations of containers and the evictions of pods, one record per line, fields by tab (below) | `kind` (`terminated`, `evicted`), `reason`, `namespace`, `from`, `to` (unix seconds) |

**`crate`: the CPU of a container in cores.** Off by default; `--signals=crate` (chart: `config.signals={crate}`)
adds one series per container with the key `crate<TAB>node<TAB>namespace<TAB>pod<TAB>container`. A value is the
increase of the container's CPU counter over the increase of the kubelet's own timestamp, between two observations of
the same container: `0.25` is a quarter of a core. It is a gauge, so on level 1 and above `agg=max` is the **peak in
cores** of the window, `avg` the mean and `count` the coverage (`agg=count`); `workloads?metric=crate` and
`nodes?...&metric=crate` give the lines of containers like `ccpu`. A slot has no value (a gap, not a zero) when it has
no rate: the first value of a series, an observation that cAdvisor repeated (same kubelet timestamp), a counter that
went down (a restart or a new instance), a gap of more than `max(3 steps, 30 s)` between two observations. The peak
has the resolution of what the kubelet reports, about 10 s: a burst shorter than that is not seen. For a p95 over 14
days read level 0 of `crate`; the default `--raw-retention` is 14 days (1209600 s; it was 7 days before the release that has `crate`), so it needs no setting, but a replica that was set to less must be set back; older time has `max` and `avg` only (no distribution is
kept). **For a recommendation of CPU switch on `crate` and `start` together** (`--set 'config.signals={crate,start}'`): `crate` is the CPU in cores, but it finds a restart only by a counter that went down, so `cstart` (a new start time) is what marks a new instance of the container; the coarse extrema of `ccpu` are cumulative seconds and cannot be used instead. The counter `ccpu` stays; its extrema on a coarse level are cumulative CPU seconds, not cores. Added after 0.1.1.

**`events`: why a container was restarted or a pod evicted.** Off by default; `--events` (chart: `events.enabled=true`,
`events.retention`, 365 days by default) starts a thread that **watches the pods** and writes a record when the
kubelet writes a termination into the pod's status. It needs the verbs `list` and `watch` on pods (the chart adds
`watch` only when events are on). Kubernetes keeps only the last termination of a container (`lastState`) and a
count (`restartCount`), so a status that is not read before the next restart is lost: this is why the log watches
and does not poll. When the count jumps by more than one, the ones that were overwritten are counted in `missed`
of the record of the one that is left. **Two restarts that the kubelet writes in one status cannot be told apart**:
that is the limit, and it is the kubelet's, not ours. A status is written some time after the kill (not
measured here).

A record **folds** the same pod (uid), container, reason and exit code within one calendar hour (UTC, by the time of
the termination) into one line with a count, so a crash loop is at most 24 lines a day for each kind of
termination. One line, fields by tab, oldest `lastAt` first; `-` is "none":

| # | Field | Meaning |
|---|---|---|
| 1 | kind | `terminated` (a container ended and was restarted, or ended with a failure), `evicted` (a pod evicted from a node; the container is `-`) |
| 2 | reason | `OOMKilled`, `Error`, `Completed`, `ContainerCannotRun`, `DeadlineExceeded`, `Evicted`, or the kubelet's own word for another one |
| 3-5 | namespace, pod, container | |
| 6 | exit code | `137` is a kill by signal 9; with `OOMKilled` it is the kernel's OOM kill |
| 7, 8 | firstAt, lastAt | unix seconds of the first and of the last termination folded in |
| 9 | count | terminations folded in |
| 10 | missed | terminations that the status overwrote before it was read, counted at the one that is left |
| 11 | restartCount | the pod's count when the last one was seen |
| 12 | workingSet | bytes of the container's memory at the last scrape **before** the kill (the kubelet's own time of the sample; up to about 20 s older than the kill); `-` when the series is not known |
| 13, 14 | memLimit, memRequest | bytes of the container's memory limit and request at that time; `-` for none |
| 15 | qos | `Guaranteed`, `Burstable`, `BestEffort` |
| 16, 17 | node, uid | |

The log is kept apart from the series, in its own files ([format.md](format.md)), and is repaired between replicas by
the day. A replica that starts later has the earlier days from its peers, and a day that two replicas saw differently
ends with the larger count of each record. A status that is already in the pod when ringstore starts (its last
termination) is recorded once; what happened before that and was overwritten is not known. Not run: the cost of the
watch on a real API server, and the time between a kill and its record.

**`cstart`: the start time of a container.** Off by default; `--signals=start` (chart: `config.signals={start}`) adds
one series per container with the key `cstart<TAB>node<TAB>namespace<TAB>pod<TAB>container`, from the line
`container_start_time_seconds` of the answer ringstore already reads (no new request). The value is the **start time of
the running instance in unix seconds**; it is the same for as long as the instance lives, and a new value means the
container was restarted. On level 1 and above read `last`, `min` and `max`: `min` below `max` means a restart inside the
window (with more than one restart only the first and the last start time are seen). `avg` of a time stamp means
nothing. `workloads?metric=cstart` gives lines like `ccpu`. It does not give the **number** of restarts (`restartCount`
is in the pod status, which ringstore does not read yet). It does not change `crate` or `cthr`: those still find a
restart only by a counter that went down, so a new instance whose counter has already passed the old one by the next
scrape is not seen. Added after 0.1.1.

**`cthr` and `cthrs`: CPU throttling of a container.** Off by default; `--signals=throttle` (chart:
`config.signals={throttle}`) makes a second request per node, to `/metrics/cadvisor` (a larger answer than
`/metrics/resource`; its cost is not measured yet), and keeps two series per container, with the key
`cthr<TAB>node<TAB>namespace<TAB>pod<TAB>container` and `cthrs<TAB>...`. `cthr` is the **share of the CFS periods in
which the container was throttled**, from 0 to 1: the increase of `container_cpu_cfs_throttled_periods_total` over the
increase of `container_cpu_cfs_periods_total` between two observations. `cthrs` is the **seconds spent throttled per
second** (`container_cpu_cfs_throttled_seconds_total`). Both are gauges: on level 1 and above `agg=max` is the worst
observation of the window, `avg` the mean, `count` the coverage; `workloads?metric=cthr` and `metric=cthrs` give lines
like `ccpu`. A slot has no value when there is no rate (see `crate`), and `cthr` has none either when the container had
no period in the interval: it was idle or has **no CPU limit**, and the two cannot be told apart from this series. The
pod's own cgroup (`container=""`) and the pause container (`POD`) are left out. A failed request to cadvisor counts in
`cadvisor_errors` of the stats line and does not stop the resource series of that round. Added after 0.1.1.

**`memkinds`, `psi` and `diskio`: more of what cadvisor knows about a container.** Each is its own value of
`--signals` (chart: `config.signals`), off by default, and all of them, with `throttle`, share **one** request per
node to `/metrics/cadvisor` (so switching on a second one costs series, not another request). The key is
`<name><TAB>node<TAB>namespace<TAB>pod<TAB>container` as for `cthr`; the pod's own cgroup (`container=""`) and the
pause container (`POD`) are left out; the bodies and `agg` are those of `ccpu`; a slot has no value when there is no
rate (see `crate`). All of them are gauges, so read `max` for the worst observation of a window.

| signal | series | what it is |
|---|---|---|
| `memkinds` | `crss` | `container_memory_rss`, bytes |
| `memkinds` | `ccache` | `container_memory_cache`, bytes (page cache: part of the working set that the kernel may drop) |
| `memkinds` | `cfail` | increase of `container_memory_failcnt` per second: how often the container hit its memory limit, which happens without an OOM kill |
| `psi` | `cpsic` | seconds the container's tasks waited for CPU, per second (`container_pressure_cpu_waiting_seconds_total`) |
| `psi` | `cpsim` | seconds waiting for memory, per second (`container_pressure_memory_waiting_seconds_total`) |
| `psi` | `cpsimf` | seconds **all** tasks were stalled on memory, per second (`container_pressure_memory_stalled_seconds_total`) |
| `psi` | `cpsii` | seconds waiting for IO, per second (`container_pressure_io_waiting_seconds_total`) |
| `diskio` | `crd` | bytes read per second, `container_fs_reads_bytes_total` |
| `diskio` | `cwr` | bytes written per second, `container_fs_writes_bytes_total` |

`psi`: pressure stall information needs a kernel and a kubelet that expose it. When cadvisor does not send the lines
there are **no series and no error**; whether a cluster sends them is seen in `/v1/series`. IO stalled is not kept
(it adds little to IO waiting). `diskio`: cadvisor sends one counter per device; ringstore takes the rate of each
device and **adds them**, and writes the sum only when every device of the container gave a rate in that round (a
device seen for the first time would make a false dip). It is for containers only: the kubelet has no clean disk
counter of a node, so there is no node disk series; use node-exporter for that. The cost of these series on a real
cluster is **not measured yet**. A failed request to cadvisor counts in `cadvisor_errors`; the counter
`throttle_rates` of the stats line counts the values written by all the cadvisor signals. Added after 0.1.1.

**`agg=count`.** On level 1 and above a window returns the number of raw scrape slots under it that held a value (3 at
most on level 1 at the default step; a level above sums the counts of its children). Coverage of a window is
`count / (slots the window spans)`; a peak (`agg=max`) of a window with a low count is a thin one. It counts
**occupied slots, not fresh observations**: a slot is the scrape round, and a kubelet value that did not change its
timestamp still fills one. Level 0 answers nothing for `agg=count` (a returned sample there is one occupied slot). A
window from a file written before the count (0.1.1 and earlier, and the windows above it, which are built from it)
answers nothing too, so "unknown" is not "zero". The `avg` of level 2 and above is weighted by the counts. Added after
0.1.1.

**`series` and the level.** With no parameter it lists the series of level 0, the raw files, as before. A series
whose raw files are gone (a pod that ended long ago) is listed only on a coarser level: ask `series?level=1`, then
read its old minimum and maximum with `ranges?key=...&level=1&agg=max`. `from` and `to` keep the series that are in
a file overlapping that time; a file is taken whole, so a level 1 file (8 h at the default step) can list a series
that has no sample at the exact time asked. A level above 9 or a value that is not a number is a 400 with the reason
(`bad level`, `from, to and level must be numbers`). Added after 0.1.1.

The bodies are **text, as on the replica port**, not JSON; only discovery
(`/apis/ringstore.zystem.io`, `/apis/ringstore.zystem.io/v1alpha1`) and errors
are JSON. A wrong request is a `Status` with code 400 and the reason (`key is
required`, `bad level or agg`, `bad or missing parameter`); a path of the group
that does not exist is 404; with the group off (`--api-read` not given) every
path of it is a 404 that names the flag. Every resource has the one verb
`list`, whatever the path form.

## Steps

1. Turn it on. With the Helm chart ([helm.md](helm.md)) the metrics API must be
   on too, because the read group uses its port and its certificate:

   ```bash
   helm upgrade --install ringstore oci://ghcr.io/zystem/charts/ringstore \
     --version 0.1.1 --namespace monitoring --reuse-values \
     --set api.read.enabled=true --set api.read.apiService.create=true
   ```

   `api.read.apiService.create` makes the `APIService`
   `v1alpha1.ringstore.zystem.io`; it needs `api.apiService.caBundle` (the CA
   that signed the certificate in `api.existingSecret`, base64) and replaces
   nothing: the name is new. Without the chart: add `--api-read` to the
   replicas and apply an `APIService` like the one in
   [../deploy/apiservice.yaml](../deploy/apiservice.yaml) for group
   `ringstore.zystem.io` and version `v1alpha1`. This needs a chart that has
   these values (the published 0.1.1 and later; 0.1.0 does not).
2. Check that the API server reaches the replicas: `kubectl get apiservice
   v1alpha1.ringstore.zystem.io` shows `AVAILABLE True`.
3. **Grant a role.** The chart makes a ClusterRole named
   `RELEASE-ringstore-NAMESPACE-reader` (the verb `list` on `series`, `ranges`,
   `workloads` and `nodes` of the group) and binds it to nobody. Bind it to the
   people who may read:

   ```bash
   kubectl create clusterrolebinding ringstore-readers \
     --clusterrole=ringstore-monitoring-reader --group=sre
   ```

   (the name is `<fullname>-<namespace>-reader`; `kubectl get clusterrole | grep
   reader`).
4. Read, with the kubeconfig of that person:

   ```bash
   kubectl get --raw /apis/ringstore.zystem.io/v1alpha1/series | head -3
   kubectl get --raw "/apis/ringstore.zystem.io/v1alpha1/ranges?key=$(printf 'ccpu\tNODE\tNS\tPOD\tCONTAINER' | jq -sRr @uri)&from=UNIX&to=UNIX"
   ```

   A person with no role sees `Error from server (Forbidden): series.ringstore.zystem.io is
   forbidden: User "..." cannot list resource "series" in API group
   "ringstore.zystem.io" at the cluster scope`.

## What to know

- **A reader of this group sees every namespace and pod name**, like a reader
  of the replica port ([security.md](security.md)). Bind the role only to people
  who may see all of them: there is no per-namespace role.
- **Which replica answers is the Service's choice.** Replicas hold almost the
  same data ([repair.md](repair.md)); two reads can differ in a value.
- **One connection at a time** is served on `--api-port` by one thread, the
  same as the metrics API: a long answer delays the HPA's read. Ask for a
  range, not for years of level 0.
- It is **not a streaming API** for a UI; the replica port with the client
  certificate stays for tools that run inside the cluster network.
- The group name is `ringstore.zystem.io` (a constant in
  `src/ringstore/readapi.nim`); the group is `v1alpha1`: it may change before a
  `v1`.

## What was run

**Tests (2026-12-11):** `tests/t_readapi.nim` (8 cases) through
`tools/ci.py` (11 of 11 programs passed, also with `--asan`; statement
coverage 83.8%): the routes, the discovery documents, the series, a range and the lanes of a
workload and of a node equal to what the replica port answers for the same
data, the 400 and 404 Status bodies, a client whose name is not allowed gets 403, a client from
another CA or with none is refused; `tests/t_metricsapi.nim` checks that the group
is a 404 without `--api-read`. `tools/helm_check.py` (18 cases) checks the new
values.

**Home cluster (2026-12-11):** Kubernetes 1.36, 6 nodes, 3 replicas from the
local chart with the image built for the test, `api.read.enabled` and
`api.read.apiService.create`, namespace removed at the end. The APIService was
`Available`; metrics-server's `v1beta1.metrics.k8s.io` was not touched and still
answered 6 nodes. As the administrator `kubectl get --raw` returned discovery
and 462 series. Acting as a test user (`--as`) with no role: `Forbidden`. After
a ClusterRoleBinding to the reader role: 462 series, a range of 8 values, 10
lines of node lanes; a request with no `key` is a `BadRequest` with the reason.
**Not run:** a person with a real kubeconfig of their own (the test used
impersonation), a group binding, other Kubernetes versions, reads by an
HPA-sized load.
