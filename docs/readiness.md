# Readiness

Kind: reference, with one how-to (the probe). Why replicas need repair at
all: [repair.md](repair.md).

A replica that has just started has gaps: the time it was down. A Service
that sends reads to it before repair has filled them would show the gaps. A
replica therefore says when it is **ready**, and a Service sends reads only
to ready replicas. `/healthz` is something else: it only says that the
process is up (a liveness probe).

## Rules

A replica is ready when all three hold:

1. **It has caught up with its peers.**
   - At least one repair pass ran, and
   - no queued unit ends within the last `--ready-window` seconds (default
     600). Older units may still be queued: they are repaired in the
     background and do not hold readiness back.
   - A peer that does not answer holds it back only for `--ready-grace`
     seconds from the start (default 180). After that it counts as caught
     up when nothing recent is queued, so that replicas that start together
     do not wait for each other for ever.
   - Without peers (repair is off, or the peer name resolves to nobody but
     us) it is caught up at once.
   - Once reached, "caught up" is kept: a gap that opens later is repaired
     within about a minute and does not take the replica out of service.
2. **It scrapes.** The last good round is not older than 3 steps (30 s by
   default). A round is good when more than half of the nodes answered; a
   single node that is down does not make the replica unready.
3. **Its clock agrees with the cluster's** (within `--max-clock-skew`, see
   [clock.md](clock.md)). While it does not, nothing is stored.

A unit that fails to repair (the peer answers with an error) is not kept in
the queue: it is tried again at the next pass, and does not hold readiness
back.

## Where to ask

| What | How |
|---|---|
| `GET /readyz` on the read API | `200 ready`, or `503` and the reason as the body |
| `ringstore ready --port=PORT --tls-ca=FILE --tls-cert=FILE --tls-key=FILE` | prints the answer; exit status 0 only for `200` |
| `ready=true` in the stats line | the same state, every `--stats-every` seconds |

The read API needs a client certificate, and the kubelet cannot present
one, so a probe runs `ringstore ready` in the container with the replica's
own certificate (an `exec` probe). Options of the command: `--host`
(default `127.0.0.1`), `--server-name` (default `ringstore`, the name the
certificate carries).

Reasons in the body of a `503`:

| Body | Meaning |
|---|---|
| `not ready: catching up with the peers` | no pass ran yet, or recent units are still queued (before the grace is over, also a peer that did not answer) |
| `not ready: no good scrape round yet` | caught up, but no round has had answers from more than half of the nodes |
| `not ready: the last good scrape round is older than 3 steps` | scraping has stopped or failed for 30 s or more |
| `not ready: our clock differs from the cluster's, nothing is stored` | the clock check failed; it comes first, before the other reasons |

## Settings (`ringstore run`)

| Flag | Default | Meaning |
|---|---|---|
| `--ready-window=SECONDS` | 600 | units ending within this time must be repaired before the replica is ready |
| `--ready-grace=SECONDS` | 180 | how long a peer that does not answer is waited for |

A change needs a restart.

## How to: a Kubernetes probe

```yaml
readinessProbe:
  exec:
    command: ["ringstore", "ready", "--port=8445",
              "--tls-ca=/tls/ca.pem", "--tls-cert=/tls/tls.crt", "--tls-key=/tls/tls.key"]
  periodSeconds: 10
  timeoutSeconds: 5
```

The probe goes to `--ready-port` (the chart sets `--ready-port=8445`, on `127.0.0.1` only), a listener with a
thread of its own, so it does not wait behind the requests of peers on `--listen` (`repair_req_ms_max` in the
stats line is the longest one; the replica port is served by `--workers` threads, 3 by default). Without
`--ready-port` the probe has to use `--listen`; then `timeoutSeconds` must be more than the 1 s default,
or the probe can time out behind a repair request and the replica leaves the endpoints for a while.

Run on 2026-12-16: `tests/t_server.nim` holds every worker of a server with 3 workers by slow clients
(connections without a handshake): the probe port answers at once and a normal request is served while two
workers are held; with 1 worker the same test fails. `tools/helm_check.py` (22 cases) and `tools/ci.py` (15
test programs) passed. Memory of the threads, measured on one machine with the musl build: about 0.1 MiB idle, and a peak 1.0 MiB higher
when three large replies are built at once ([measurement](measurements/2026-12-16-port-threads.md)). **Not run:**
this manifest in a cluster, and the size of a replica there with 3 workers.

Do **not** use `ringstore ready` as a liveness probe: it exits 1 while the
replica is catching up, and the kubelet would restart it for that. For
liveness, a `tcpSocket` probe on the port shows that the process accepts
connections (the server counts each such probe as a refused connection,
because no TLS handshake follows). `/healthz` needs a client certificate
too, so it is of no use to the kubelet; a liveness endpoint without one is
not built.

## What was run

**Tests (2026-12-09).** `tests/t_ready.nim`, 9 cases (the last one for the clock), and one case of
`tests/t_server.nim`, all passed through `tools/ci.py`:

- no peers: ready after the first good round;
- peers: not ready before a pass, not ready with recent units queued, ready
  when they are done;
- a peer that does not answer: not ready until the grace is over, and not
  ready with a recent queue even after it;
- "caught up" kept when a gap opens later;
- stale scraping: not ready after 3 steps, ready again after a good round;
- which queued units count as recent;
- `/readyz` answers `200 ready` or `503` with each reason, over mTLS, while
  `/healthz` stays `200`.

**Home cluster (2026-12-09).** Two processes on the developer machine, each
scraping the 6 nodes, asked with `ringstore ready` once a second.

| Case | Result |
|---|---|
| B alone for 150 s | ready |
| A starts empty with B as its peer | `not ready: catching up with the peers` for about 3 s, ready 4.2 s after the start; repaired 3 units, 6 750 slots (15 rounds × 450 series) |
| C starts empty, its only peer does not exist (`--ready-grace=30`) | `catching up` until 31 s (log: "caught up with the peers after 31 s"), ready at 32.4 s |

**Not run:** the probe in a Pod, replicas started together, `--peer-dns`,
a peer that is slow rather than down, stale scraping on a real cluster (the
rule is tested only as a value).
