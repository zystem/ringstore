# Measurement on a real cluster: all signals and events (2026-12-14)

Kind: record. **One short run (7 minutes of data), one cluster.** It does not show
what 14 days or a large cluster cost.

## What was run

The published chart and image **0.2.0** (`helm upgrade --install ... --version 0.2.0`),
3 replicas, in the namespace `ringstore-measure` of the cluster `admin@home`
(6 Talos nodes, Kubernetes v1.37.1, 113 pods, 148 containers), with
`config.signals={crate,start,throttle,memkinds,diskio,psi}` and `events.enabled=true`,
the chart's other values as they are. Read: the `stats` line of each replica after
445 s, and `kubectl top pod`.

## What was seen (replicas 0, 1, 2, at t = 445, 455, 439 s)

| | value |
|---|---|
| series | 2 110, 2 112, 2 112 (about 14 for each of the 148 containers, plus pods and nodes) |
| `rss_kib` (steady) | 4 300, 4 444, 4 300 (about 4.2 MiB) |
| `hwm_kib` (peak) | 8 684 to 8 772 (about 8.5 MiB); it was already 8 708 at t = 35 s, so the peak is in the first seconds, not growth |
| `cpu_m` (the program's own count) | 31.2, 31.0, 34.3 |
| `kubectl top pod` | 25m, 33m, 31m CPU (memory 2Mi: it is the working set, not the RSS) |
| `round_ms_max` | 2 370, 1 812, 1 719 (a round reads every node, as one replica) |
| errors | `errors=0`, `cadvisor_errors=0`, `event_errors=0`, `write_errors=0` |
| events | 5 records seen, 1 relist |
| `bytes_written` | about 2.1 to 2.3 MB in 7.5 minutes (compressed spans, not the final size) |

## What it says, and what it does not

## Each signal alone (two runs, same day)

The same chart and image, the release upgraded with one set of options at a time (a new
rollout each time), the `stats` lines of the 3 replicas read after 270 s (run 1: the mean
of the last 3 lines) and after 420 s (run 2: the mean of the last 8). `cpu_m` of the
program is the millicores of the **last stats interval** (30 s), not the average since the
start. Means of the 3 replicas:

| options | run | cpu_m | rss_kib | hwm_kib | series |
|---|---|---|---|---|---|
| none | 1 (a replica 22 min old) | 17.0 | 2 923 | 4 917 | 526 |
| none | 2 | 23.0 | 3 032 | 4 915 | 526 |
| none, again | 2 | 28.0 | 2 959 | 4 773 | 534 |
| crate + start | 1 | 3.1 | 2 969 | 4 565 | 818 |
| crate + start | 2 | 20.5 | 3 045 | 4 984 | 807 |
| crate + start, again | 2 | 31.9 | 3 079 | 4 847 | 896 |
| throttle | 1 | 20.7 | 2 647 | 3 984 | 549 |
| memkinds | 1 | 24.5 | 3 048 | 4 697 | 951 |
| diskio | 1 | 27.9 | 2 973 | 4 355 | 758 |
| psi | 1 | 29.7 | 3 084 | 4 249 | 1 055 |
| events only | 1 | 14.5 | 4 053 | 8 783 | 526 |
| all six and events | 1 | 40.2 | 4 312 | 8 825 | 2 093 |
| all six and events | 2 | 60.6 | 4 329 | 8 713 | 2 114 |

**What is firm**
- **Memory is reproducible.** With no events the steady RSS is about 3 MiB and the peak
  (`hwm_kib`) is below 5 MiB, whatever signals are on; the signals add a few hundred
  KiB to the RSS at most. With `events` the RSS is about 4.0 to 4.3 MiB and **the peak is
  8.7 to 8.8 MiB in every run that has events and in none that has not**, so the peak that
  is above 8 MiB comes from the pod watch (the first list of the pods and the parse of
  its pages), not from the signals. That the cause is the first list is a reading of this
  table and of the code, not shown with a profiler.
- **Series**: none 526 to 534, `crate`+`start` 807 to 896, `memkinds` 951, `diskio` 758,
  `psi` 1 055, all about 2 100 (148 containers, 6 nodes): about 14 for each container with
  every signal, as in the doc of the agent mode.

**What is not firm: the CPU.** The same options gave 17, 23 and 28 m (none), 3.1, 20.5 and
31.9 m (`crate`+`start`) and 40 and 61 m (all). The spread between runs of one
configuration is as large as the difference between configurations, and it drifted up
during the day while other work ran on the cluster. **No cost of one signal in CPU can be
read from these runs.** What can be said: a replica with no signal at all used 17 to 28 m,
so most of the 31 m seen with everything on is the base (each replica reads the resource
metrics of every node each round), not the signals; with everything on it was 40 to 61 m.
To separate them the runs need a quiet cluster, several repeats in a random order, and
the CPU of the process read from `/proc` over a long window, not from one stats line.

## What the first run said, and what it does not

- **Memory** (first run): the steady RSS (about 4.3 MiB) with all six signals and the pod watch is
  inside 8 MiB, **but the peak `hwm_kib` (about 8.5 MiB) is not**: it is in the start (the table above
  puts it on the events, not on the signals). Whether a limit of 8 MiB would kill a replica
  at the start is not run.
- **CPU**: about 31 m for each replica is **far more than the 7 to 9 m of the signals** in
  [2026-12-13-signals.md](2026-12-13-signals.md), measured on a stand-in API. Each replica
  reads every node, and the cost of the cadvisor answers of a real kubelet is
  larger than the stand-in's. The runs of each signal alone did not separate the signals
  from the base (see above).
- **Series per container**: 14, as estimated (15 at most); the estimate of 75 000
  series for 5 000 containers in [../agent-mode.md](../agent-mode.md) holds as a count.
- **Not run:** a text exposition (it does not exist yet), 14 days, a cluster of
  thousands of containers, a restart or a rolling update under the signals, the CPU cost of
  one signal (the runs above are too noisy), the replica under a memory limit of 8 MiB.
