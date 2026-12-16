# The metrics.k8s.io API

Kind: reference (what it answers, the settings) with the steps to register
it. What was run is at the end.

ringstore can answer the `metrics.k8s.io/v1beta1` API that `kubectl top`
and the Horizontal Pod Autoscaler read, so that it can take the place of
metrics-server for them. It answers `nodes` and `pods` (list and get), and
`pods` with a **label selector** (`?labelSelector=`), which is what the HPA
asks with. The API is off unless `--api-port` is given, and then nothing of
it (no thread, no snapshot, no labels) takes memory.

## How it works

- A listener of its own on `--api-port`, in its own thread, with its own
  identity. The API server's aggregator calls it with the client certificate
  of the front proxy, which comes from another CA than the one of the
  replicas; the replica port (`--listen`) and the repair calls are not
  changed.
- The values come from a snapshot in memory of the last two values of the
  container and node CPU and memory series, written by the scraping loop
  after each round. The read API of the store reads files, which are up to a
  window (1 minute) behind; this one is not.
- **CPU** is a rate, in nanocores (`123n`): the difference of the counter
  between the last two values, divided by the time between them. The times
  are the ones the kubelet puts on its numbers (it refreshes them about
  every 10 to 15 s, so two scrapes can see the same value; only a value with
  a newer time counts). The answer's `window` is that time, for example
  `15.5s`. **Memory** is the last working set, in `Ki`. A pod is the list of
  its containers.
- **Labels of pods** come from the listing of pods that the replicas already
  make for the owners (every 300 s, and within 30 s when a scraped pod is in
  no listing yet): the same answer holds the labels, so there is no extra
  request. They are kept in memory only, one string per live pod, and only
  when `--api-port` is given. A label that changes on a living pod is seen
  up to 300 s later; the labels of a new pod, within 30 s.
- **Selectors** are the forms Kubernetes writes (selector.nim): `a=b`,
  `a==b`, `a!=b` (also true when `a` is absent), `a`, `!a`, `a in (x,y)`,
  `a notin (x,y)`, joined by commas. A pod that is in no listing yet is left
  out of an answer that has a selector (its labels are not known); without a
  selector it is in.
- Left out of an answer: a series whose last value is older than
  `--api-max-age`, a counter that went back (a restart), a series with one
  value only, a container that has only the CPU or only the memory, and a
  pod that has no container left.

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `--api-port=PORT` | none: the API is off | the port of the listener (TLS). `0` is a free port. A restart is needed |
| `--api-client-ca=FILE` | required with `--api-port` | the CA of the aggregator's client certificate: `requestheader-client-ca-file` of the cluster |
| `--api-cert=FILE`, `--api-key=FILE` | required | the server certificate the APIService trusts (its name is the Service's, for example `ringstore-api.NAMESPACE.svc`), EC P-256 |
| `--api-allowed-names=A,B` | `front-proxy-client` | the common names (CN) the client certificate may have; **an empty list lets in every certificate of the CA** (dangerous) |
| `--api-max-age=SECONDS` | `180` | a series older than this is left out |
| `--api-read` | off | also serve the read API as the group `ringstore.zystem.io` on this port ([read-api.md](read-api.md)); without it the paths of that group are a 404 |
| `--bind=IPV4` | all | the address, as for the read API |

A client with no certificate, or from another CA, is refused at the
handshake; one from the right CA with another name gets `403`.

## Register it

1. Get the CA of the front proxy and make the server certificate:

   ```
   kubectl -n kube-system get configmap extension-apiserver-authentication \
     -o jsonpath='{.data.requestheader-client-ca-file}' > front-ca.pem
   ```

   Make a certificate for the name `ringstore-api` (and
   `ringstore-api.NAMESPACE.svc`) with your own CA, and put `ca.pem`
   (the front proxy's CA), `tls.crt` and `tls.key` in the Secret
   `ringstore-api-tls`.
2. Apply [deploy/ringstore.yaml](../deploy/ringstore.yaml): the flags, the
   Secret's mount and the Service `ringstore-api` are in it. Only the
   replicas that are ready get requests.
3. Remove metrics-server's APIService, or scale metrics-server down, then
   set `caBundle` in [deploy/apiservice.yaml](../deploy/apiservice.yaml) to
   the base64 of the CA that signed `tls.crt` and apply it. **It has the
   name of metrics-server's APIService and takes its place.**
4. `kubectl get apiservice v1beta1.metrics.k8s.io` says `True`, and
   `kubectl top nodes` answers.

## Not supported

- `<` and `>` in a selector, and a selector on `nodes` (ringstore keeps no
  node labels): `400` with a message. A **field selector** is `400` too.
- Only JSON; no protobuf, no `Table` format, no `watch`.
- No OpenAPI document (`/openapi/v2` answers `404`).

## What was run

**Tests (2026-12-10 and 2026-12-11).** `tests/t_metricsapi.nim`, 10 cases
with the TLS listener: rates and memory, what is left out, the window from
the kubelet's times, the paths, the discovery documents, nodes and pods
listed and one by one (JSON parsed, not matched as text), `404` and `400`
as `Status`, `403` for a name that is not allowed, a handshake refused for
another CA and for no certificate. The tests ran with the glibc build; the static build ran in the
cluster (below), not in these tests.

**Home cluster (2026-12-11)**, 6 nodes, 3 replicas with the static image,
asked through `kubectl port-forward` with a client certificate of the name
`front-proxy-client` from a test CA. The real metrics-server was left as it
was and asked at the same time (`kubectl get --raw`).

| Check | Result |
|---|---|
| nodes, first version (the CPU rate between the last two scrapes) | memory equal; CPU within a few per cent, but a pod could show `0n` where metrics-server showed 23m: the kubelet gave the same number twice |
| the same after the rate was taken between the kubelet's own times | the 12 pods looked at, in `kube-system`, differ by at most 1 per cent in CPU (most by 1 nanocore) and memory is equal when the sample is the same |
| the pods of 25 namespaces | the same set of pods in each as metrics-server's (0 pods only in one of the two) |
| a client with another name | `403`; a selector: `400` with the message |
| the replicas | resident peak 3.7 MiB, 1.5 millicores, 462 series |

The two answers are not of the same instant, so a value can differ when
one side has a newer sample.

**Through the real aggregator (home cluster, 2026-12-11).** The
APIService `v1beta1.metrics.k8s.io` was pointed at the Service of the 3
replicas for a few minutes and put back after (it was `insecureSkipTLSVerify:
true` before; the cluster has no HPA). The server certificate had the names
`ringstore-api`, `ringstore-api.ringstore-test.svc` and `...svc.cluster.local`,
and the Secret's `ca.pem` was the cluster's own `requestheader-client-ca-file`
(the CA of this Talos cluster has an empty subject; that works).

| Check | Result |
|---|---|
| the first try, with a CA of my test as `--api-client-ca` | `Available: False`, "tls: unknown certificate authority": the aggregator's client certificate was refused, as it must be |
| the second try, with the cluster's requestheader CA, name `front-proxy-client` (the default) | `Available` at once; `kubectl get --raw /apis/metrics.k8s.io/v1beta1` and `kubectl top nodes` showed the 6 nodes; `kubectl top pods -n kube-system` and `kubectl top pods -A` (81 rows) answered |
| `kubectl top pods -l ...` (that day's version, before the labels) | `Error from server (BadRequest): label and field selectors are not supported (ringstore has no pod labels)` |
| after | the APIService is metrics-server's again, `Available: True` |

The answers of the second try came from ringstore (the message of the
selector is its own); the values were not compared with metrics-server's in
that run, they were in the one above.

**Labels and selectors (2026-12-11).** `tests/t_selector.nim` (9 cases: every
form, absent labels, a key matched whole, empty values, what is refused)
and `tests/t_metricsapi.nim` (11 cases, with the selector through the
listener: `app=web`, `app=web,tier=x` in a namespace, `app notin (web)`, `tier`,
`!tier`, `app in (web,db)`, a pod in no listing, a bad selector, a selector
on nodes, a field selector).

Memory of one replica on the stand-in API of `bench/mock_api.py` (5 000
series, 1 247 pods with 5 labels each), 130 s, glibc build:

| | resident peak |
|---|---|
| without `--api-port` | 6.8 MiB (no label is read or kept) |
| with `--api-port` | 7.6 MiB (the thread, the snapshot and the labels together) |

**The HPA on the home cluster (2026-12-11).** The APIService was pointed at
ringstore for a few minutes again and put back (`insecureSkipTLSVerify:
true`, `Available: True`; the test namespaces and the cluster role were
deleted). A Deployment `burn` of 2 pods (busybox, a loop, request 50m, limit
200m) ran for 90 s first; then the APIService was switched and the HPA (CPU
50 per cent of the request, 2 to 4 replicas) was created after it.

| Check | Result |
|---|---|
| that ringstore answered, not metrics-server | a field selector got `400 field selectors are not supported`, which ringstore says and metrics-server does not |
| `kubectl top pods -n hpa-test -l app=burn` | the 2 pods, 201m and 200m |
| the HPA | at 20 s: 2 replicas, desired 4, CPU 402 per cent (200m of 50m is 400); at 30 s: 4 replicas. Conditions `ScalingActive: ValidMetricFound`, `ScalingLimited: TooManyReplicas` (4 is the maximum) |

A first try of this check was dropped: the HPA was created before the
switch and scaled the Deployment on metrics-server's numbers, so it proved
nothing about ringstore. Only one HPA, one run; no scale down was watched.

**Not run:** several HPAs at once (each worker of the listener answers one connection at a
time and opens a new TLS session for each request); scale down; a long run;
several clients at once (each worker of the listener answers one connection at a time);
the static build under the tests (it ran in the cluster); a rotation of the
certificates (a replica reads them at start).
