# Lanes: workloads stitched at read time

Kind: explanation, with the API as a reference at the end.

A series key holds the metric, node, namespace, pod and container. So when a
pod is replaced (a rollout, an eviction) or moved to another node, new
series start. A reader usually wants something else: "replica 0 of
StatefulSet db" or "the one pod of Deployment web", as one line over time.
A **lane** is that line. It is built when the data is read, from the series
that are stored. Nothing is merged on disk.

## Owners

A pod that is gone is no longer in the API. So ringstore keeps the owner
of each pod with the data:

- every window file and sealed segment has an owner table of the pods it
  holds series of;
- when a span is sealed, the tables go up one level with it;
- replica repair carries the tables like the slots (see
  [repair.md](repair.md));
- the tables are deleted with the data that needs them.

The owners come from a listing of pods:

- pods are asked for as `PartialObjectMetadataList`, 10 per page;
- the listing runs every 300 s, and at most every 30 s while the scrape
  shows a pod whose owner is not known;
- it needs the right to list pods in every namespace.

Owners of pods that are no longer listed are kept in memory while the
current window holds their series. For a query, the owner tables of every
file that holds time of the window are merged.

| Pod's controller | Recorded as |
|---|---|
| a ReplicaSet whose name ends with `-<pod-template-hash>` | `Deployment`, name without the hash |
| another ReplicaSet | `ReplicaSet` |
| StatefulSet, DaemonSet, Job, Node (a static pod), … | that kind and name |
| none | `Pod`, the pod's own name |

A pod that no replica ever saw in a listing has no record. This happens
when it lived less than one listing period, or when it ran before any
replica started. It reads as kind `Pod`, with a lane of its own. When the
owner becomes known later, it goes into the next window's table, and from
then on the pod is stitched.

## How pods are put into lanes

| Workload kind | Lane |
|---|---|
| StatefulSet | the ordinal: `db-0` is lane `0` on any node |
| DaemonSet | the node: every pod of the set on that node, one after another |
| Deployment, ReplicaSet | see below; lanes are numbered `0`, `1`, … |
| anything else | one lane per pod, named after the pod |

For a Deployment or ReplicaSet, pods are taken in the order they first
appear. Each pod is placed by the first of these rules that applies:

1. Some lane is free (its pod ended before this one started): the pod takes
   the lane that became free last.
2. No lane is free, but a lane's pod ends within `grace` seconds (600 by
   default) after this one starts, as in a rolling update: the pod takes
   that lane.
3. Otherwise the pod opens a new lane.

So a 1-replica Deployment reads as one lane through its rollouts.

In a lane, the series (one *piece* each: one pod on one node) follow one
another in time and do not overlap. When the next piece starts, the earlier
one is cut. In a rolling update, the old pod's last points (the overlap) are
not shown in the lane. All containers of a pod share its lane, and each
container is a lane line of its own.

Lane numbers depend on the window you ask for: lanes are numbered in the
order they appear in it.

**Counters.** `ccpu`, `pcpu` and `ncpu` are cumulative CPU seconds. They
start again from a low value in a new pod. A client that computes rates
starts again at every `piece` line.

## API

Both requests are served over mutual TLS (see `src/ringstore/server.nim`).
Fields that are empty are written `-`.

```
GET /v1/workload?namespace=NS&kind=KIND&name=NAME&metric=M[&container=C]
                [&from=UNIX&to=UNIX][&level=N][&agg=last|min|max|avg|count][&grace=600]
GET /v1/node?node=NODE&metric=M[&container=C][&from=..&to=..][&level=..][&agg=..][&grace=..]
```

| Parameter | Required | Default | Meaning |
|---|---|---|---|
| `metric` | yes | none | `ccpu`, `cmem` (per container), `pcpu`, `pmem` (per pod), `ncpu`, `nmem` (node; `/v1/node` only) |
| `namespace`, `kind`, `name` | `/v1/workload` | none | the workload, `kind` as in the table of owners |
| `node` | `/v1/node` | none | the node |
| `container` | no | every container | one container only |
| `from`, `to` | no | everything | window, unix seconds, both ends included |
| `level`, `agg` | no | `0`, `last` | as in `/v1/range` |
| `grace` | no | `600` | seconds, see the rules above |

A missing or bad parameter gets `400`. The answer is `text/plain`, chunked:

```
lane <namespace> <kind> <workload> <lane> <container>
piece <pod> <node> <first unix> <last unix>
<unix> <value>
...
```

`/v1/node` with a node metric gives one lane, `lane - Node <node> - -`. With
a pod or container metric it gives the lanes of every workload that had pods
on that node. Lanes are counted among the pods on that node only.

Cost: every series of the metric is read twice (once to find where it
starts and ends, once to send it). Only one series is in memory at a time.
For a week at level 0 that is up to 60 480 points, about 1 MiB; use
`level=1` for long windows.

## What was run (2026-12-09)

- Through `tools/ci.py`, all passed:
  - `tests/t_lanes.nim`, 11 cases;
  - 2 new cases in `tests/t_server.nim`: lanes over mTLS and the `400`
    answers;
  - the owner cases in `tests/t_repair.nim`.

  The cases cover:
  - owners from ownerReferences and pod-template-hash;
  - an owner table round-trip;
  - owners kept in window files and carried up when a span is sealed;
  - a windowed history;
  - a 1-replica rolling update reading as one lane;
  - a replaced replica taking the free lane;
  - a pod busy past `grace` opening a new lane;
  - StatefulSet lanes across nodes;
  - DaemonSet lanes and per-container lanes;
  - the window cutting pieces;
  - node views, including a pod with no owner;
  - two replicas stitching the same lanes after repair.
- On the home cluster, 3 minutes under `MemoryMax=8M` and `CPUQuota=10%`
  (`tools/measure.py`), a first version that wrote owners to `owners.log`,
  against `main` without lanes:

  | | main | owners.log version |
  |---|---|---|
  | anonymous memory, max | 0.75 MiB | 0.66 MiB |
  | cgroup `memory.peak` | 1.8 MiB | 2.7 MiB |
  | CPU, average | 0.32 m | 0.47 m |

  95 pods were recorded: DaemonSet 36, Deployment 34, StatefulSet 13,
  Node 9, Pod 3. With 25 pods per page and no `malloc_trim`, the anonymous
  memory reached 4.1 MiB. That is why pages are now 10 pods and the memory
  is handed back after each listing. The run of the final version (owners
  in the files, 1-minute windows, two replicas) is in
  [repair.md](repair.md#what-was-run).
- Not run: `/v1/workload` and `/v1/node` on real data over days, a real
  rollout, 5 000 series, a run in a Pod with its own RBAC.
