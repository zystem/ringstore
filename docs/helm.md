# Installing with Helm

Kind: how-to (the steps) and reference (the values). The chart is
[deploy/helm/ringstore](../deploy/helm/ringstore). It makes the same objects
as [deploy/ringstore.yaml](../deploy/ringstore.yaml) (what a Pod needs is in
[deploy.md](deploy.md)), with the settings as values.

**The chart and the image are published by a release**
([releasing.md](releasing.md)): `oci://ghcr.io/zystem/charts/ringstore` and
`ghcr.io/zystem/ringstore`. **0.1.0 and 0.1.1 were published on 2026-12-11, 0.2.0 on 2026-12-13** (the read group of [read-api.md](read-api.md) is in 0.1.1, not in 0.1.0). For an
image you built yourself ([static.md](static.md)) install the chart from a
checkout with `--set image.repository=YOUR/REGISTRY/ringstore`.

## Install

1. Make the identity of the replicas: one certificate with the name
   `ringstore`, for server and client use, and the CA that signed it, in a
   Secret of the namespace. Nothing is printed by these commands.

   ```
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

   The last command prints `secret/ringstore-tls created`. Plan the renewal:
   a replica reads the files when it starts.

   **With cert-manager** (an `Issuer` or `ClusterIssuer` that signs with a CA is in the
   cluster) leave this step out and set `tls.certManager.enabled=true` and
   `tls.certManager.issuerRef.name=ISSUER` (and `.kind=ClusterIssuer` for a cluster
   issuer) in the next step: the chart makes the `Certificate` (the name `ringstore`,
   server and client use, an ECDSA P-256 key, 1 year, renewed 30 days before the end)
   and mounts its Secret, mapping the key `ca.crt` of cert-manager to the file `ca.pem`.
   **An issuer that is an intermediate CA works:** a replica sends every certificate of
   `tls.crt` (its own first, then the intermediate CAs; at most 4), and trusts the first
   certificate of `ca.pem` (the root, or the intermediate itself). Before this change only
   the first certificate was sent, so the other side could not build the chain to a root
   and refused it (`BearSSL error 62`, `X509_NOT_TRUSTED`).
   **A renewed certificate is read when a replica starts**, so after a renewal restart
   the replicas (`kubectl rollout restart statefulset/ringstore`), or set
   `statefulSetAnnotations` for a tool that does it, such as Reloader
   (`reloader.stakater.com/auto: "true"`). A replica that is not restarted keeps
   the old certificate until it expires, and then its peers refuse it. Reading a
   renewed certificate without a restart is not built. **Not run:** a renewal in a cluster.
2. Install:

   ```
   helm install ringstore deploy/helm/ringstore -n monitoring \
     --set image.repository=REGISTRY/ringstore --set image.tag=TAG \
     --set tls.existingSecret=ringstore-tls --wait
   ```

   It prints (cut) `NAME: ringstore`, `STATUS: deployed`, `REVISION: 1` and
   the notes. With `--wait` it returns when the 3 replicas are `Ready`; on
   the home cluster that was after 17 s.
3. `kubectl -n monitoring get pods -l app.kubernetes.io/instance=ringstore`
   shows `ringstore-0` to `ringstore-2`, each `1/1` (a release name that does not
   contain `ringstore` gives `RELEASE-ringstore-0`).

To also answer the metrics.k8s.io API (the Secret for it, and the APIService
that takes metrics-server's place) see [metrics-api.md](metrics-api.md); the
values are below.

## Upgrade, remove

- `helm upgrade` with changed values restarts the replicas one at a time (a
  StatefulSet), and the PodDisruptionBudget keeps two of three. On the home
  cluster an upgrade that changed `config.statsEvery` took 25 s, and the
  volumes were kept.
- `helm uninstall` removes the objects, including the cluster role. **The
  volumes (`data-...`) stay**, as a StatefulSet leaves them; delete them
  yourself when the data is not wanted. Without `persistence.enabled` the
  data is gone with the Pods.

## Values

Every value, its default, and what a change does. The schema
(`values.schema.json`) refuses a value that is not listed, and numbers
out of range. A change of `config.*`, `api.*`, `extraArgs`, `image` or
`resources` restarts the replicas.

| Value | Default | Meaning |
|---|---|---|
| `image.repository` | `ghcr.io/zystem/ringstore` | the image, without the tag; must not be empty; set it for an image you built |
| `image.tag` | the chart's `appVersion` | |
| `image.pullPolicy`, `imagePullSecrets` | `IfNotPresent`, none | |
| `replicaCount` | `3` | replicas fill each other's empty slots: use at least 2 |
| `clusterDomain` | `cluster.local` | for the name repair uses to find the peers |
| `tls.existingSecret` | none, **required** unless `tls.certManager.enabled` | Secret with `ca.pem`, `tls.crt`, `tls.key`; exclusive with `tls.certManager.enabled` |
| `tls.caKey` | `ca.pem` | the key of the CA in that Secret (`ca.crt` for a Secret that cert-manager made) |
| `tls.certManager.enabled` | `false` | the chart makes a `Certificate` and uses its Secret |
| `tls.certManager.issuerRef.name`, `.kind`, `.group` | none, **required** when enabled, `Issuer`, `cert-manager.io` | the issuer; `kind` is `Issuer` or `ClusterIssuer` |
| `tls.certManager.duration`, `.renewBefore` | `8760h`, `720h` | 1 year, renewed 30 days before the end |
| `statefulSetAnnotations` | none | annotations of the StatefulSet, for a tool that restarts it after a renewed certificate |
| `config.step` | `10` | seconds per slot |
| `config.windowSlots` | `6` | slots per window file (1 minute) |
| `config.signals` | `[]` | optional signals, each costs series: `[crate]` keeps the CPU of containers in cores ([read-api.md](read-api.md)); `[start]` (with `[crate]` for a CPU recommendation: [read-api.md](read-api.md)) keeps the start time of every container, which marks a restart ([read-api.md](read-api.md)); `[throttle]` keeps how much a container is throttled by its CPU limit, from a second request per node to `/metrics/cadvisor` (not measured yet: see [read-api.md](read-api.md)); `[memkinds]`, `[diskio]` and `[psi]` keep more series of containers from the same request (see [read-api.md](read-api.md)); an unknown name is refused |
| `events.enabled`, `events.retention` | `false`, `31536000` | the log of terminations of containers and evictions of pods ([read-api.md](read-api.md)): a watch on all pods, so the ClusterRole also gets `watch` on pods; `retention` in seconds (365 days). Off: no thread, no files, no right |
| `config.rawRetention`, `config.retention` | `1209600`, `2592000` | seconds the 10 s and the 30 s data are kept (14 and 30 days; the first was 7 days before the release that has `crate`). The volume defaults (`persistence.size` `1536Mi`, `emptyDirSizeLimit` `512Mi`) are **not sized for 14 days of a large cluster**: a synthetic week of 5 000 series was 1.3 GB ([deploy.md](deploy.md)), so size the volume for your number of series |
| `config.statsEvery`, `config.repairEvery` | `30`, `60` | seconds |
| `config.maxClockSkew` | `60` | seconds; `0` = **no check of the clock** (dangerous: a wrong clock stores wrong data) |
| `config.readyWindow`, `config.readyGrace` | `600`, `180` | readiness, see [readiness.md](readiness.md) |
| `api.enabled` | `false` | the metrics.k8s.io API; off = no port, no memory |
| `api.port`, `api.service.port` | `8444`, `443` | the container's port and the Service's |
| `api.existingSecret` | none, required if enabled | `ca.pem` (the cluster's `requestheader-client-ca-file`), `tls.crt`, `tls.key` |
| `api.allowedNames` | `[front-proxy-client]` | **an empty list lets in every certificate of that CA** |
| `api.maxAge` | `180` | seconds; an older series is left out |
| `api.read.enabled` | `false` | also serve the read API as the group `ringstore.zystem.io`, so that a kubeconfig and RBAC are enough to read ([read-api.md](read-api.md)); makes the reader ClusterRole; needs `api.enabled`; a restart |
| `api.read.apiService.create` | `false` | make the `APIService` `v1alpha1.ringstore.zystem.io` (a new name: nothing is replaced); needs `api.apiService.caBundle` |
| `api.apiService.create` | `false` | **takes the place of metrics-server's APIService** (same name; Helm does not take over an APIService it does not own, so remove metrics-server's first; not run) |
| `api.apiService.caBundle` | none, required if `create` | base64 of the CA that signed `api.existingSecret`'s `tls.crt` |
| `persistence.enabled` | `false` | a volume per replica; off = `emptyDir` |
| `persistence.size`, `.storageClass`, `.accessModes` | `1536Mi` (1.5 GiB), cluster default, `[ReadWriteOnce]` | |
| `persistence.emptyDirSizeLimit` | `512Mi` | when `persistence.enabled` is off |
| `resources` | request 10m, 16Mi; limit 64Mi memory | the measured peak is 4 to 12 MiB ([deploy.md](deploy.md)) |
| `serviceAccount.create`, `.name`, `.annotations` | `true`, generated, none | |
| `rbac.create` | `true` | a ClusterRole (`nodes`, `nodes/proxy`, `pods`: read only) named with the release and the namespace |
| `podDisruptionBudget.enabled`, `.maxUnavailable` | `true`, `1` | |
| `podAnnotations`, `podLabels`, `priorityClassName`, `nodeSelector`, `tolerations`, `affinity`, `topologySpreadConstraints` | empty | as in any chart |
| `extraArgs` | `[]` | more arguments for `ringstore run` |

The Pods run as user 65532 with a read-only root file system, no
capabilities, and the default seccomp profile (a namespace with the
`restricted` Pod Security level accepts them).

## What was run

**`python3 -I tools/helm_check.py` (2026-12-10):** 15 cases, no cluster:
`helm lint`; the errors for a missing image, TLS Secret and API Secret; the
objects and the arguments of the defaults; the image tag; the API on and its
Service; the APIService only when asked and with a CA; volumes; the switches
for the cluster role, the service account and the budget; the names; the
values of `config`; the schema refusing a typo, `replicaCount=0`, a port out
of range, a bad pull policy; and that every `--option` the chart passes is
one `src/ringstore.nim` reads. (It caught a real fault: Helm wrote
`retention: 2592000` as `2.592e+06`; the chart now writes integers.) Results:
`build/helm_check.xml` (JUnit). CI job `chart`.

**Home cluster (2026-12-14), the chart of this tree with the published image 0.2.0, cert-manager
of the cluster**: a test `Issuer` of kind CA (a self-signed root made by cert-manager),
`tls.certManager.enabled=true` and `persistence.enabled=true`: `helm upgrade --install --wait`
made the `Certificate` (Ready after 18 s), its Secret with `ca.crt`, `tls.crt`, `tls.key`, 3 of 3
`Ready`, 3 volumes of `1536Mi` `Bound`; the replicas repaired each other over TLS 1.3
(`repair_passes` rising, `repair_errors=0`). A renewal was forced (the revision of the
Certificate went from 1 to 3, the Secret changed); the replicas that were not restarted went on
working; **one replica restarted with the new certificate repaired with the two that held the old
one** (`repair_errors=0`, 4 slots filled), so a rolling restart after a renewal works with a mixed
set. The test namespace was removed afterwards. **Not run:** the end of the validity of an old
certificate (what a replica that is never restarted does), a CA that is renewed, an `Issuer` other
than a CA one, Reloader.

**Home cluster (2026-12-10)**, Helm 3.20.0, Kubernetes 1.36, 6 nodes, the
static image: `helm install` with volumes (1 Gi, `directpv-min-io`) and the
API on, `--wait` returned after 17 s with 3 of 3 `Ready`, 3 volumes `Bound`,
a headless Service, the API Service and the budget made; the API (through
`kubectl port-forward` with a test front-proxy client certificate) answered
the 6 nodes and a pod query with `labelSelector`; `helm upgrade` (one value
changed) took 25 s, ended with 3 of 3 `Ready` and the new argument in the
Pods; `helm uninstall` removed the cluster role and left the 3 volumes. The
APIService made by `api.apiService.create` was checked by the API server
with a dry-run `create` under another group name (accepted), not created
(the real one is metrics-server's).

**Home cluster (2026-12-11), the published release 0.1.0**, Helm 3.20.0, the
same cluster: the same steps with `oci://ghcr.io/zystem/charts/ringstore
--version 0.1.0` and `ghcr.io/zystem/ringstore:0.1.0` (the cluster pulled the
image with no pull secret): `helm install` with volumes and the API on
returned with 3 of 3 `Ready` and 3 volumes `Bound`; the API answered the 6
nodes and a pod query with `labelSelector`; `helm upgrade` took 69 s and ended
with 3 of 3 `Ready` and the new argument; `helm uninstall` removed the cluster
role and left the 3 volumes (the test namespace was then deleted).

**Not run:** `api.apiService.create=true` for real; other Kubernetes or Helm
versions; a restart of
all replicas with `persistence.enabled` off; a renewal of the certificates.
