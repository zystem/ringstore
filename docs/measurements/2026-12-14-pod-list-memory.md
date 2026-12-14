# Memory peak of the first list of the pods (2026-12-14)

Kind: record. One cluster, one machine, three runs for each size.

## Why

The measurement of [2026-12-14-admin-home.md](2026-12-14-admin-home.md) put the peak
of memory (`hwm_kib`) of a replica at 8.7 to 8.8 MiB in every run with the events log
(the watch of the pods) and below 5 MiB in every run without it. The peak is in the first
seconds: the first list of the pods reads a page of 20 pods whole and parses it into a JSON
tree, and a real pod is large.

## What was run

A build of the code of 0.3.0 with the page size (`ListPage` in `podevents.nim`) changed, run
**on this machine against the API server of the cluster `admin@home`** (6 nodes, 113 pods,
148 containers), with the token of the ServiceAccount of the chart's release (the
ClusterRole of the chart: nodes, nodes/proxy, pods), `--duration=50`, no listener, a new
data directory for each run; the `hwm_kib` of the last `stats` line (the peak of the whole
replica: the scrape of 6 nodes, every signal, the pod watch). It is **not** a replica in
the cluster (no image of this build was made), so the values differ from the 8.7 MiB seen
there for the same code: here the peak with 20 pods was 10.7 to 11.1 MiB.

| pods in a page | `hwm_kib`, three runs |
|---|---|
| 20 (0.3.0) | 10 692, 11 100, 10 964 |
| 5 | 7 088, 7 248, 7 240 |
| 4 | 7 420, 6 908, 6 680 |
| 2 (chosen) | 6 368, 6 336, 6 572 (final build: 6 196, 6 264, 6 256) |
| 1 | 5 928, 5 956, 6 080 |

All runs: `event_errors=0`, 1 relist, the same 5 to 9 events.

## What it says

- The page size is the main part of the peak: from 20 to 2 pods it fell by about 4.5 MiB (40 %).
  With 1 pod it falls 0.4 MiB more; the chosen 2 keeps the number of requests of the first list at
  half of that.
- **The cost** is more requests at the start (and at a relist after an expired watch): 57 for
  113 pods, about 5 000 for 10 000 pods. Not measured on a large cluster.
- **Not run:** a replica in the cluster with this change (the peak there is expected to fall by
  the same 4 to 5 MiB, not shown), a cluster with large pods, musl, the memory with a limit of
  8 MiB.
