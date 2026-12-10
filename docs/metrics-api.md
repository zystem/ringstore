# The metrics.k8s.io API

Kind: reference (what it answers, the settings) with the steps to register
it. What was run is at the end.

ringstore can answer the `metrics.k8s.io/v1beta1` API that `kubectl top`
reads, so that it can take the place of metrics-server for that. It answers
`nodes` and `pods` (list and get). It does not need anything the store does
not have, except one thing: **label selectors are not supported**, so the
Horizontal Pod Autoscaler, which asks for the pods of a workload by label,
cannot use it yet (see "Not supported").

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

- **Label and field selectors** (`?labelSelector=...`) get `400` with a
  message. ringstore keeps the owner of each pod, not its labels. `kubectl
  top pods -l app=x` and the HPA need them.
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
| `kubectl top pods -l ...` | `Error from server (BadRequest): label and field selectors are not supported (ringstore has no pod labels)` |
| after | the APIService is metrics-server's again, `Available: True` |

The answers of the second try came from ringstore (the message of the
selector is its own); the values were not compared with metrics-server's in
that run, they were in the one above.

**Not run:** the HPA (not supported, and the cluster has none); a long run;
several clients at once (the listener answers one connection at a time);
the static build under the tests (it ran in the cluster); a rotation of the
certificates (a replica reads them at start).
