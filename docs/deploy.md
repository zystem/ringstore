# Running in a cluster

Kind: how-to (the steps), with the settings that matter in a Pod and what was
run. The image is the static build from [static.md](static.md).

## What a Pod needs

- **The API server.** Replicas scrape the kubelets through the API server's
  node proxy and list the pods. In a Pod they log in with the service
  account token: `--server=https://kubernetes.default.svc
  --server-name=kubernetes.default.svc --ca=.../serviceaccount/ca.crt
  --token-file=.../serviceaccount/token`. The file is read again for every
  request, so a token that the kubelet replaces is picked up. The account
  needs `get` and `list` on `nodes`, `get` on `nodes/proxy`, and `list` on
  `pods`.
- **One identity for the read API and for the peers.** A certificate with the
  name `ringstore` that allows server and client use (see
  [repair.md](repair.md)), the CA that signed it, and the key, in a Secret.
- **A headless Service that lists the replicas before they are ready**
  (`publishNotReadyAddresses: true`). Repair finds the peers by its name
  (`--peer-dns`); a replica that is not ready yet must be listed, or two
  replicas that start together never find each other. Reads, from a
  different Service, go to ready replicas only.
- **The readiness probe** is the `exec` probe of [readiness.md](readiness.md).
- `POD_IP` from the downward API, so that a replica leaves itself out of the
  peers.

## Steps

1. Make the certificate and put the three files in a Secret named
   `ringstore-tls` in the namespace (`ca.pem`, `tls.crt`, `tls.key`).
   `openssl x509 -req ... -extfile` with
   `subjectAltName=DNS:ringstore` and
   `extendedKeyUsage=serverAuth,clientAuth` makes one; or use a certificate
   of your own CA with the same name and uses.
2. Push the image and set `image:` in [deploy/ringstore.yaml](../deploy/ringstore.yaml).
3. `kubectl apply -f deploy/ringstore.yaml`. This creates the service
   account, a cluster role and its binding, the headless Service and a
   StatefulSet of 3 replicas.

The pods are `Ready` after about a minute, and the log of each says, for
example:

```
caught up with the peers after 3 s
```

## Settings used here

| Setting | Value | Why |
|---|---|---|
| `--token-file=FILE` | the service account token | login to the API server without a client certificate; read at every request |
| `--data` | an `emptyDir` (the sample) or a volume | the replicas refill an empty disk from their peers; a volume makes a restart short (see the volume check) |
| memory | request 16 Mi, limit 64 Mi | the measured peak was 4.5 MiB (450 series) and 12.2 MiB (5 000 series, while pulling a week) |
| `readOnlyRootFilesystem`, user 65532, no capabilities | | the image has nothing else in it |

## What was run

**Home cluster (2026-12-10)**, 6 nodes (Talos, Kubernetes 1.36), namespace
`ringstore-test`, image from a private registry, 3 replicas started at
once (`podManagementPolicy: Parallel`) and removed after the run.

| Check | Result |
|---|---|
| the static image in a Pod | pulled, ran as user 65532 on a read-only root |
| login with the service account token, scrape of 6 nodes | all 3 replicas: 462 series per round, 0 scrape errors, 0 late samples |
| `--peer-dns` with the headless Service | all 3 found their peers |
| 3 replicas started together | "caught up" after 0 s, 3 s and 3 s; all `Ready` when first looked at, at 62 s of age |
| the exec probe `ringstore ready` | works; `Ready` on all 3 |
| a replica deleted at 7 min, its disk empty | new Pod running after 2.4 s, `Ready` after 13.1 s (the probe runs every 10 s); caught up after 4 s; 10 units repaired, 24 016 slots and 864 owners filled; 0 repair errors |
| after that, digests of the 9 units of each replica, asked over mTLS through `kubectl port-forward` | equal on all 3 (0 of 9 differ) |
| memory, CPU after 9 min | resident peak 3.8 to 4.5 MiB; 4 to 13 millicores |
| clock check against the API server's `Date` | 317 to 323 ms, 0 rounds not stored |

**Volumes and a rolling update (home cluster, 2026-12-10).** The same 3
replicas with a `volumeClaimTemplate` of 1 Gi (`directpv-min-io`), after 8
minutes of data:

| Check | Result |
|---|---|
| `kubectl scale` to 2 for 3 minutes, then back to 3 | `ringstore-2` was gone after 1.4 s, its volume stayed; back `Ready` after 14 s |
| digests of 13 units on each replica, 70 s later | equal, so the 3 minutes were filled in |
| a rolling update (a changed annotation of the template) | finished after 25.5 s; at least 2 of 3 pods were `Ready` all the time |
| digests of 15 units on each replica, 2 min after | equal on all 3 (0 of 15 differ) |
| counters of the replicas after the update | 0 late samples, 0 scrape errors, 0 repair errors |

The first run of this check did not log the repair counters of the replica
that came back after the 3 minutes (its log ended with the Pod), so the
number of filled slots is not recorded; the digests are.

**5 000 series and a week of data (the developer machine, 2026-12-10).**
Not a cluster: a stand-in for the API server (`bench/mock_api.py`: 6 nodes,
1 247 pods of one container, 5 000 series, answering in 10 to 50 ms) and a
week of synthetic data written by `bench/genweek.nim` (60 480 slots of 5 000
series, 302 400 000 samples, 1.3 GB, 84 sealed spans of two hours). Replica
B started on that week and scraped the stand-in; replica A started with an
empty disk, with B as its peer, both under `MemoryMax=64M`, `CPUQuota=100%`.

| What | Result |
|---|---|
| 5 000 series scraped | 5 000 series, round 13 to 90 ms, 0 errors, 0 late samples |
| memory, resident peak | A 12.2 MiB while it pulled the week (the first run: 9.5 MiB); B 6.5 MiB |
| A ready | after 28.6 s (the recent units come first, the old ones go on in the background) |
| the week pulled in | first run: **not finished after 25.6 min** (16 of 84 spans). After the repair change below: **the queue was empty at 25.4 min**, 0 repair errors, digests of all 113 units equal on A and B |
| third run, after the peer's fetch change below | queue empty at **13.7 min** (824 s), 0 repair errors, digests of all 101 units equal; resident peak 8.8 MiB, round 140 ms at most; 4 400 fetch requests, 91 ms on average (before: 147 ms) |
| fourth run, after a fetch batch of 500 series | queue empty at 7.3 min (440 s), 0 repair errors, digests of all 95 units equal; 522 requests in total; resident peak 12.2 MiB, round 106 ms at most |
| fifth run, a batch of **400** series (the one kept) | queue empty at **7.3 min** (438 s), 0 repair errors, digests of all 94 units equal; 534 requests in total; resident peak 11.9 MiB, round 107 ms at most |
| bytes written by A | first run 8.1 GB, 251 seals (for 59 million of 302 million slots); after the change 6.3 GB, 165 seals, for the whole week (1.3 GB of data; the rest is the windows, patches and the aggregates of level 1) |
| the longest flush in A | 51 ms in the last 20 s of the second run (its maximum over the run was not logged; the first run: 6.0 s, a seal of a span of 5 000 series, in a step of 10 s) |

What this shows, and what was changed:

- A replica with 5 000 series is small. The scraping holds up (A: round 97 ms at most, resident peak 8.8 MiB while it pulled the week).
- **The first run pulled a week slowly and wastefully.** A unit of 5 000
  series needed 50 fetch requests and does not fit in the time a step leaves
  for repair. The unit was stopped with "no time left in this step" (counted
  as an error), and `maintain` sealed the span again at every flush with the
  patches so far. The cause (a seal per flush) was found in the code; a trace
  was not made.
- **The change:** a unit that runs out of time in a step is not an error, it
  goes on first in the next step (`StepOutOfTime`), and its span is held
  (`Store.hold`) so that it is sealed once, after the last patch. A test
  (`tests/t_repair.nim`, "a unit that does not fit in a step...") checks it
  with 530 series and 2 fetch requests.
- **A second change, at the peer:** a `fetch` of 100 series used to read
  and decompress all 5 000 series of the span (about 140 ms) and drop 4 900
  of them. `mergeRange` now skips the entries that were not asked for by
  their index entry. Together with the first change the week takes 13.7 min
  instead of 25.4 (the same machine, one run each). A test checks that a
  fetch returns only the series asked for. Threads were not used: the peer's
  read server is one thread, so requests from several threads would wait for
  each other there. A connection that is kept between requests was not
  made either, for the same reason: it would hold the one thread of the
  read server, and the probes and the readers would wait.
- **A third change: a batch of 400 series per fetch** (it was 100). The
  server did the work of a request in about 10 ms (measured alone on the
  prepared week), but a request took 91 ms, so the rest is probably the setup
  of the connection (mutual TLS for every request; not measured by itself).
  400 series are 6.8 KB of query, which fits the 8 KiB header limit of the
  read server (a test checks the longest request, with 512 bytes to spare),
  so that limit did not change. A unit takes about 13 fetch requests. The
  week took 7.3 min with 500 series and with 400, so 400 stays: 450 would
  save one request per unit and leave about 390 bytes of room. The cost is
  memory while a batch is in flight: the resident peak of A went from 8.8 to
  about 12 MiB. A replica that asks for 400 series needs a peer of this
  version (an older peer answers 400 to more than 100); replicas of two
  versions in one cluster do not repair each other until both are updated.
- The week was made again for the second run (the first one had gone stale);
  the numbers of the two runs are from the same machine, one run each.
- The values are synthetic (ramps), so the sizes of the files are not the
  sizes of real data. A is busy about a fifth of its CPU quota while it
  pulls: the step, not the CPU, is the limit. Not tried: a longer repair
  budget per step.

An earlier start of this check failed for a reason of the test, not of
ringstore: the test certificates had expired, and the replica said only
`TLS write failed, BearSSL error 54` (which is "not trusted"). The message
should say it in words; not done.

**Not run:** a node that goes down, other Kubernetes versions, aarch64, the
5 000 series in Pods of the cluster (the cluster has about 95 pods), the
static image with `--bind`.
