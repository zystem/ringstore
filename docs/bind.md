# Where the read API listens

Kind: reference.

| Flag | Default | Meaning |
|---|---|---|
| `--listen=PORT` | none (no read API) | the port of the read API and of the repair requests; 0 = a free port chosen by the kernel |
| `--workers=N` | 3 | threads that serve `--listen`, each one connection at a time (1 to 16); a long request of a peer holds one of them, not the others |
| `--ready-port=PORT` | none | a second listener on `127.0.0.1` only, with a thread of its own, that serves `/healthz` and `/readyz` (404 for any other path); mutual TLS as the replica port. `0` = a free port. A probe on it never waits behind a request on `--listen` |
| `--bind=IPV4` | all IPv4 addresses (`0.0.0.0`) | the address to listen on; `127.0.0.1` for a local reader only |

A change needs a restart. `--bind` needs `--listen`. An address that is not
IPv4 (a name, an IPv6 address, `10.0.0.999`) stops the program at start
with `--bind must be an IPv4 address, got: ...`. IPv6 is not supported.

The read API needs a client certificate from the CA given in `--tls-ca`
whatever the address, so `--bind` narrows who can reach the port; it does
not replace the certificate. In a Pod, leave `--bind` out: the kubelet's
`exec` probe uses `127.0.0.1`, and the peers and the Service use the Pod's
address (see [readiness.md](readiness.md), [repair.md](repair.md)).

## What was run

**Tests (2026-12-09).** One case in `tests/t_server.nim` through
`tools/ci.py` (6 of 6 programs passed): a server bound to `127.0.0.2`
answers `/healthz` there, and a connection to the same port on `127.0.0.1`
is refused.

**Home cluster (2026-12-09).** `--bind=10.0.0.999` and `--bind=::1` exit 1
with the message above; `--bind=127.0.0.2` runs for 12 s and stops
normally.

**Not run:** `--bind` in a Pod, and a bind to an address the machine does
not have.
