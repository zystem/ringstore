# ringstore

[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/17991/badge)](https://www.bestpractices.dev/projects/17991)

ringstore keeps the CPU and memory use of the nodes and containers of a
Kubernetes cluster for days, in a few megabytes of memory, and answers
`kubectl top` and the Horizontal Pod Autoscaler like metrics-server does.

It scrapes every kubelet through the API server, writes the values into small
files on a disk, and runs as 2 or more replicas that repair each other's gaps.
There is no database and no leader.

## When to use it, and when not

Use it when:

- you want **one small component** that both answers `metrics.k8s.io` and
  remembers 14 days of every series (30 days at a coarser step), instead of
  metrics-server with a short memory;
- you can give each replica a disk (a volume, or an `emptyDir` that the other
  replicas refill).

Do not use it when:

- you need **a query language, labels of your own, alerts or dashboards**.
  It stores CPU and memory of nodes and containers, nothing else. Use a
  metrics system for that;
- you need **exact values**. Replicas scrape at slightly different moments, so
  their values differ a little, and a slot a replica has is never replaced
  from a peer ([repair.md](docs/repair.md));
- you need metrics of anything but nodes and containers, or a cluster that
  has no kubelet resource endpoint.

## The parts

```
 kubelet x N  <--- API server node proxy ---  replica 0 ---+
                                              replica 1 ---+-- repair each other (mTLS)
 kubectl top, HPA --- aggregator ---> API port  replica 2 ---+
 a reader (your tool) -----------------> read API (mTLS)
```

Each replica is one process. It scrapes, keeps its own files, serves the read
API on `--listen` (and the repair calls between replicas), and, only when
`--api-port` is given, the `metrics.k8s.io` API.

## Install in a cluster

Needs Helm 3.13 or newer (`--dry-run=server`), `kubectl`, `openssl`, and a
cluster whose kubelets answer `/metrics/resource` (every current one does).

> **Published: 0.3.6 (2026-12-19).** The chart `oci://ghcr.io/zystem/charts/ringstore`
> and the image `ghcr.io/zystem/ringstore:0.3.6` are public and signed
> ([docs/verifying-releases.md](docs/verifying-releases.md)). The commands below
> were run on 2026-12-11 on one 6-node cluster with the chart and image of
> **0.1.0** (install with volumes and the metrics API, upgrade, uninstall; see
> [docs/helm.md](docs/helm.md)). **Not run:** the same install with 0.3.6 (its
> assets were verified on 2026-12-19, see
> [docs/verifying-releases.md](docs/verifying-releases.md)); the chart of 0.2.1 with
> cert-manager was run on 2026-12-14 ([docs/helm.md](docs/helm.md)), with the image of 0.2.0.

**1. The identity of the replicas**, one certificate named `ringstore` and its
CA, in a Secret. The commands print nothing, except the last one
(`secret/ringstore-tls created`):

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
  -keyout ca.key -out ca.pem -subj /CN=ringstore-ca
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout tls.key -out tls.csr -subj /CN=ringstore
printf 'subjectAltName=DNS:ringstore\nextendedKeyUsage=serverAuth,clientAuth\nbasicConstraints=CA:FALSE\n' > ext.cnf
openssl x509 -req -in tls.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 365 \
  -extfile ext.cnf -out tls.crt
kubectl create namespace monitoring
kubectl -n monitoring create secret generic ringstore-tls \
  --from-file=ca.pem=ca.pem --from-file=tls.crt=tls.crt --from-file=tls.key=tls.key
```

**2. A dry run first.** The API server checks the objects and nothing is
created. The version is pinned with `--version`; do not leave it out, or Helm takes
the newest chart.

```bash
helm upgrade --install ringstore oci://ghcr.io/zystem/charts/ringstore \
  --version 0.3.6 --namespace monitoring \
  --set tls.existingSecret=ringstore-tls \
  --dry-run=server
```

It prints `NAME: ringstore`, `STATUS: pending-install`, `REVISION: 1`, and then
the objects it would create (cut here to what matters). Look at:

- **`ClusterRole`**: `get`, `list` on `nodes`, `get` on `nodes/proxy`, `list`
  on `pods`, and nothing else. The binding is to the service account of the
  release.
- **`StatefulSet`**: `replicas: 3`; the image is `ghcr.io/zystem/ringstore:0.3.6`;
  the arguments hold `--peer-dns=ringstore.monitoring.svc.cluster.local:8443`,
  `--retention=2592000` and `--raw-retention=1209600`; the data is an
  `emptyDir` of 512Mi, which the other replicas refill (for a volume that
  survives, add `--set persistence.enabled=true --set persistence.size=...`).
- **`Service`**: the headless one with `publishNotReadyAddresses: true`.
  There is no `APIService`: the chart does not take metrics-server's place
  unless you ask ([docs/metrics-api.md](docs/metrics-api.md)).
- **`PodDisruptionBudget`**: `maxUnavailable: 1`.

An error here names the value (the chart refuses a value it does not know).

**3. For real.** The same command without `--dry-run=server`, and with
`--wait` so that it returns when the replicas are `Ready`:

```bash
helm upgrade --install ringstore oci://ghcr.io/zystem/charts/ringstore \
  --version 0.3.6 --namespace monitoring \
  --set tls.existingSecret=ringstore-tls \
  --wait --timeout 5m
```

It prints `STATUS: deployed` and `REVISION: 1` and the notes. Check:

```bash
kubectl -n monitoring get pods -l app.kubernetes.io/instance=ringstore
kubectl -n monitoring logs ringstore-1 | grep 'caught up'
```

Expect `ringstore-0` to `ringstore-2`, each `1/1 Running`, and a line like
`caught up with the peers after 3 s` in each log. On the home cluster, 3 replicas were `Ready`
after 17 s (local chart, image from a private registry).

To also answer `kubectl top` and the HPA, add `--set api.enabled=true --set
api.existingSecret=...`; that needs a second certificate
([docs/metrics-api.md](docs/metrics-api.md), [docs/helm.md](docs/helm.md)).

## Try it without a cluster

This is for a look at the data and the read API on a laptop; it is not how you run
the service. No cluster and no hardware are needed: `tools/demo.py` starts a stand-in for
the API server (6 nodes, 20 pods), makes test certificates with `openssl`, runs
one replica for 40 seconds, and asks its read API.

You need `python3`, `openssl` and the binary. Build the binary once (it needs
`git` and a network to fetch Nim 2.4.2 (from zystem/nim-pkg) and BearSSL; this also runs the tests;
it took 2 min 9 s on a developer machine, 2026-12-10):

```bash
python3 -I tools/ci.py --install-nim build/nim
```

It ends with every test program passed and leaves `build/ringstore`. Then:

```bash
python3 -I tools/demo.py
```

Prints (the times and values differ in every run; the `stats` lines are cut
here, they hold about 40 fields):

```
ringstore run, 40 s, step 5 s, against the stand-in API server

GET /readyz -> 200 ready

GET /v1/series -> 200, 92 series; the first 3 (fields by tab):
   'ccpu\tnode-0\tns-0\tpod-0000\tc'
   'ccpu\tnode-0\tns-12\tpod-0012\tc'
   'ccpu\tnode-0\tns-18\tpod-0018\tc'

GET /v1/range for the key 'ccpu\tnode-0\tns-0\tpod-0000\tc' -> 200, last lines (unix seconds, value):
   1796936745 0.1704
   1796936750 0.2204
   1796936755 0.2704

the replica's own lines (stderr):
   stats t=16 rss_kib=3640 hwm_kib=3640 cpu_m=0.6 series=92 samples=460 added=460 late=0 rounds=5 errors=0 ...
   stats t=31 rss_kib=3652 ... series=92 samples=736 added=736 late=0 rounds=8 errors=0 ...
   stopped: series=0 added=828 late=0 write_errors=0

exit status of ringstore: 0
```

92 series are 6 nodes x 2 and 20 pods x 4. `ccpu` is the CPU counter of a
container, in seconds. Memory is about 3.6 MiB.

**Next:** [Install in a cluster](#install-in-a-cluster), or read what it answers
([docs/metrics-api.md](docs/metrics-api.md)).

## Other ways to install

| Way | For | Page |
|---|---|---|
| Helm chart `deploy/helm/ringstore` | a cluster you keep (above) | [docs/helm.md](docs/helm.md) |
| Plain manifest `deploy/ringstore.yaml` | a trial in a cluster, by hand | [docs/deploy.md](docs/deploy.md) |
| Static musl binary and a `FROM scratch` image (`tools/static.py`) | the image you push to your registry | [docs/static.md](docs/static.md) |
| Build from source (`tools/ci.py`) | tests, development, the try-it | [Try it without a cluster](#try-it-without-a-cluster) |

Both the manifest and the chart need the Secret of step 1, and, for the
`metrics.k8s.io` API, one more with its own certificate.

## Words used here

| Word | Meaning |
|---|---|
| series | one counter or gauge of one node or one container (`ccpu`, `cmem`, `ncpu`, `nmem`); its key holds node, namespace, pod and container |
| step | seconds between scrapes (`--step`, 10) |
| slot | the value of one series for one step |
| span, window | files that cover a range of slots: a sealed span (2 h) or a window of the open one (1 min) ([format.md](docs/format.md)) |
| unit | what repair compares and fills: a span or a window |
| repair | a replica fills the **empty** slots it missed from its peers ([repair.md](docs/repair.md)) |
| lane | one line over time for "replica 0 of StatefulSet db", built at read time from the series of the pods that held that place ([lanes.md](docs/lanes.md)) |
| read API | `GET /v1/...` over mutual TLS on `--listen` |
| `metrics.k8s.io` API | what `kubectl top` and the HPA call, on `--api-port` ([metrics-api.md](docs/metrics-api.md)) |

## The other documents

The list of all pages and their kinds is [docs/README.md](docs/README.md).

| You want to | Read |
|---|---|
| know why it works this way | [repair.md](docs/repair.md), [lanes.md](docs/lanes.md), [clock.md](docs/clock.md) |
| install it | [deploy.md](docs/deploy.md), [helm.md](docs/helm.md), [static.md](docs/static.md) |
| connect `kubectl top` and the HPA | [metrics-api.md](docs/metrics-api.md) |
| read the data, or set a port | [read-api.md](docs/read-api.md) (kubeconfig and RBAC), [bind.md](docs/bind.md), [format.md](docs/format.md), the top of `src/ringstore.nim` |
| know when a replica is ready | [readiness.md](docs/readiness.md) |
| contribute | `python3 -I tools/ci.py` builds and tests; `python3 -I tools/helm_check.py` checks the chart; `python3 -I tools/docs_check.py` checks the docs |

## Status

Version 0.3.6 (2026-12-19; the first release was 0.1.0 on 2026-12-11). 0.1.0 ran on one 6-node Talos cluster (Kubernetes 1.36) with 3
replicas, `kubectl top` and one HPA through the real aggregator, and a rolling
update with volumes. What was run and what was not is at the end of each page.

**Not written yet:** a troubleshooting page, an FAQ, a production checklist.
How a release is made and verified: [docs/releasing.md](docs/releasing.md),
[docs/verifying-releases.md](docs/verifying-releases.md). Not run: aarch64,
several clusters, clusters other than the one above.

License: MIT ([LICENSE](LICENSE)).
