# Architecture

Kind: explanation. The parts of the program and how they fit; the reasons
are in [repair.md](repair.md), [lanes.md](lanes.md) and [clock.md](clock.md).

One process, `ringstore run`, has these parts (sources under `src/ringstore/`):

| Part | Source | Does |
|---|---|---|
| scrape loop | `../src/ringstore.nim` | every `--step` seconds lists nodes, asks each kubelet for `/metrics/resource` through the API server's node proxy, and every 300 s lists the pods for their owners and labels |
| HTTP and TLS client | `http.nim`, `tls.nim`, `rstls.c` | HTTP/1.1 over BearSSL; the service account token is read at every request |
| parser | `prom.nim` | turns the kubelet's text into series keys and values |
| store | `store.nim`, `codec.nim`, `format` ([format.md](format.md)) | slots of a series in window files, sealed into spans and compacted to coarser levels; zstd for the sealed files |
| clock check | `clock.nim` | compares our clock with the API server's `Date` |
| readiness | `ready.nim` | the state behind `/readyz` |
| read server | `server.nim` (thread) | mTLS `GET /v1/...` over files only; shares no memory with the loop |
| repair | `repair.nim` | asks peers which units differ, fetches and writes patches for the empty slots |
| lanes, owners | `lanes.nim`, `owners.nim` | stitch pods of a workload into lines at read time |
| metrics API | `metricsapi.nim`, `snapshot.nim`, `selector.nim`, `server.nim` (second thread) | `metrics.k8s.io/v1beta1` from a snapshot of the last two values in memory; the only shared memory, behind a lock; none when `--api-port` is not given |

```
 kubelets --(API server node proxy)--> scrape loop --> store (files)
                                          |               ^   ^
                                          v               |   |
                                   snapshot (memory)   read server   repair <--> peers (mTLS)
                                          |
                                          v
                                   metrics API --> aggregator --> kubectl top, HPA
```

A deployment is 2 or more replicas of this process, each with its own disk.
The Helm chart ([helm.md](helm.md)) makes a StatefulSet, a headless Service
for the peers, and a Service for the metrics API.
