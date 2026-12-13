# Agent mode (a design, not built)

Kind: explanation, with a reference of the metrics. **Status on 2026-12-14: nothing
here is built or run.** It is the spec agreed with the owner and with the session of
kubik, the first reader. A line that says "will" is a plan; the code does not do it
yet. When it is built, this page becomes the reference and says what was run.

## Why

ringstore is written to run beside [kubik](https://github.com/zystem/kubik) or a tool
like it. Its job is to **collect what Prometheus and VictoriaMetrics cannot get**: CPU
in cores of one container, the start time, throttling, the kinds of memory, pressure
(PSI), disk rates, and the terminations of containers with their reasons. Prometheus
and VictoriaMetrics keep none of that. In **agent mode** ringstore keeps no series
store of its own and only serves these numbers as a Prometheus text exposition; the
time series, the aggregation (`max_over_time`, `quantile_over_time`) and the
selects are done by Prometheus or VictoriaMetrics.

The metrics-server mode (`metrics.k8s.io`) is secondary: a cluster that runs ringstore
for its main purpose may switch metrics-server off, because ringstore already collects
the same numbers.

## What changes

| | store mode (today, 0.2.0) | agent mode (planned) |
|---|---|---|
| series | kept in files, 14 days raw | none: the latest slots only, in memory |
| read API | `ringstore.zystem.io/v1alpha1`, replica port | none |
| exposition | none | `GET /metrics`, plain HTTP, own port |
| events log | kept 365 days | kept for the expose window, on a small volume |
| memory budget | to be reviewed | **8 MiB**, if it fits (not measured) |
| signals and events | off by default | **on by default** (what kubik needs); the switches may go |

The budget of the agent is the old 8 MiB; the budget of the store mode is open. The
cost of the signals (about 0.4 KiB per series, measured on a stand-in API on
2026-12-13, [measurements/2026-12-13-signals.md](measurements/2026-12-13-signals.md))
and of the text rendering is **not measured in a cluster**; the measurements are made
in the cluster `admin@home`.

## The endpoint

- Its own port (the planned option `expose-port`; no port, no endpoint), **plain HTTP**, separate from
  the replica port, which needs a client certificate that Prometheus does not have.
- Protected by a **NetworkPolicy** from the chart: only the namespace of Prometheus or
  VictoriaMetrics may reach the port. The data is pod names and usage: no secrets,
  but it is the topology of the cluster.
- The chart brings a `ServiceMonitor` and a `VMServiceScrape`, **off by default**. Both
  set `honorLabels: true`, otherwise the labels `namespace` and `pod` of the scrape
  target overwrite ours.
- **Later, to be evaluated:** TLS made by cert-manager (the certificate of the server,
  and a way to tell who scrapes: TokenReview or a client certificate). Not in the first
  step.
- **The text is a snapshot file, not built in memory.** The plan is to use
  [nim-promlite](https://github.com/zystem/nim-promlite) (read, not run, for this page
  on 2026-12-14): its collector writes each line straight to a temporary file, the file is
  renamed into place, and a vendored `darkhttpd` serves `/metrics` from disk, so the
  memory does not grow with the number of series (it keeps only the table of the names
  it has already given a `# TYPE`). An estimate for 5 000 containers is 75 000 series and
  about 11 MB of text (not measured), so the data directory needs about twice that (the
  file and its temporary copy) on a disk `emptyDir`, **not** a memory-backed one. The
  cost is that a scrape sees the snapshot of the last refresh (a refresh every slot, 10 s),
  and that promlite has no TLS (the first step is plain HTTP anyway; the TLS step of
  cert-manager needs a different answer). Whether promlite is taken as it is or its file
  builder is copied is open.
- No sample timestamps in the text. A value that does not exist has **no line**; a gap
  is never a zero.

## Peaks

A gauge refreshed every 10 s and scraped every 30 s loses two of three values, and
`max_over_time` loses the short peaks. So the exposition has `_max` series: the
**maximum of the slots in the last the planned option `expose-window`** (default 60 s, a fixed window,
no state per scraper). The plain gauge is the latest slot. **The scrape interval must
be at most the expose window** (the chart says so next to the scrape settings).
Readers take peaks from `_max` and the 95th percentile from the plain gauge, which
then is a percentile "of the scrape samples", one slot per scrape.

## The metrics

Labels of a container series: `node`, `namespace`, `pod`, `container`. All are gauges
(a rate is a gauge, no `_total`). Only the signals that are on are exposed.

| Metric | Type | Labels | Source series |
|---|---|---|---|
| `ringstore_container_cpu_cores` | gauge | node, namespace, pod, container | `crate` |
| `ringstore_container_cpu_cores_max` | gauge | same | `crate`, max of the window |
| `ringstore_container_memory_working_set_bytes` | gauge | same | `cmem` |
| `ringstore_container_memory_working_set_bytes_max` | gauge | same | `cmem`, max of the window |
| `ringstore_container_memory_rss_bytes` | gauge | same | `crss` |
| `ringstore_container_memory_cache_bytes` | gauge | same | `ccache` |
| `ringstore_container_memory_limit_hits_per_second` | gauge | same | `cfail` |
| `ringstore_container_cpu_throttled_periods_ratio` | gauge, 0..1 | same | `cthr` |
| `ringstore_container_cpu_throttled_seconds_ratio` | gauge, seconds per second | same | `cthrs` |
| `ringstore_container_start_time_seconds` | gauge | same | `cstart` |
| `ringstore_container_pressure_cpu_waiting_ratio` | gauge | same | `cpsic` |
| `ringstore_container_pressure_memory_waiting_ratio` | gauge | same | `cpsim` |
| `ringstore_container_pressure_memory_stalled_ratio` | gauge | same | `cpsimf` |
| `ringstore_container_pressure_io_waiting_ratio` | gauge | same | `cpsii` |
| `ringstore_container_fs_read_bytes_per_second` | gauge | same | `crd` |
| `ringstore_container_fs_write_bytes_per_second` | gauge | same | `cwr` |
| `ringstore_pod_memory_working_set_bytes` | gauge | node, namespace, pod | `pmem` |
| `ringstore_pod_memory_working_set_bytes_max` | gauge | same | `pmem`, max of the window |
| `ringstore_node_cpu_cores` | gauge | node | `ncpu`, as a rate |
| `ringstore_node_memory_working_set_bytes` | gauge | node | `nmem` |
| `ringstore_node_memory_working_set_bytes_max` | gauge | node | `nmem`, max of the window |
| `ringstore_info` | gauge, 1 | version | the program |
| `ringstore_signal_enabled` | gauge, 1 or 0 | signal = `crate`, `start`, `throttle`, `memkinds`, `psi`, `diskio`, `events` | the settings |

`ringstore_signal_enabled` lets a reader say "signal X is not enabled" instead of
showing nothing.

### Terminations (the events log)

One set of series for each record of the log `events` ([read-api.md](read-api.md)),
exposed while the record is within the planned option `events-expose-window` (default 7 days; it bounds
the cardinality). All are gauges; a record folded per hour can change its value, so
none of them is a counter and `rate()` must not be applied.

Labels of a termination of a container: `namespace`, `pod`, `container`, `reason`,
`exit_code`, `uid`, `qos`. **No `node`.** A reader applies a record once, by
(`uid`, the value of `..._termination_timestamp_seconds`); `uid` is needed because a
StatefulSet reuses the pod names.

Labels of an eviction: `namespace`, `pod`, `uid`, `node`, `reason` (`Evicted`); the
container is not a label.

| Metric | Source field |
|---|---|
| `ringstore_container_termination_timestamp_seconds` | `lastAt` |
| `ringstore_container_termination_first_timestamp_seconds` | `firstAt` |
| `ringstore_container_terminations_count` | `count` (the folded number) |
| `ringstore_container_terminations_missed_count` | `missed` |
| `ringstore_container_termination_working_set_bytes` | the working set before the kill; no line when it is `-` |
| `ringstore_container_termination_memory_limit_bytes` | the limit; no line when `-` |
| `ringstore_container_termination_memory_request_bytes` | the request; no line when `-` |
| `ringstore_container_restart_count` | the count of the pod when last seen |

**How old the events are.** In the Prometheus mode the events a reader sees are as old
as the expose window plus what the volume of the events log kept. A reader must scrape
at least once per window. The log needs its own small volume in agent mode, because the
pod watch gives only the last termination of a container ([read-api.md](read-api.md));
the series do not need one.

## Open points

- The name of the switch for the mode (`agent`?) and what the chart does with the
  replicas, the read API and `APIService` in agent mode.
- Whether the switches the options `signals` and `events` are removed, or only default to on.
- The real cost in a cluster: memory of the agent with all signals, the time to render
  the text, the size of the answer. To be measured in `admin@home`.
- TLS through cert-manager.
