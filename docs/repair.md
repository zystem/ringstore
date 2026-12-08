# Replica repair

Kind: explanation, with the wire format as a reference at the end.

Every replica scrapes the kubelets on its own. When a replica misses
scrapes (a restart, a slow round, a node it could not reach), it fills the
gaps from another replica. It only fills **empty** slots: a value it has
stays, even when the peer has a different value for that slot (the
replicas scrape at slightly different moments, so their values differ).
No replica is the source of truth, so no replica is a single point of failure.

## How it works

- **Names.** Local ids differ between replicas (each one numbers keys in
  the order it first sees them). On the wire a series is named by the
  FNV-1a 64 hash of its key.
- **Digest.** When a span is sealed, its segment gets a *presence digest*
  in its header. For each series a hash is made of the key hash and the bits
  of the filled slots, and the digest is the sum of these hashes. The values
  do not count, and neither does the order of the series. Two replicas with
  the same slots filled have the same digest.
- **A pass** (every `--repair-every` seconds, 300 by default) asks each
  peer for the digests of its sealed spans. A span is put in the queue when
  all of these hold:
  - it is sealed here, and not past retention;
  - its digest differs from ours, or we have no segment for it;
  - this pair of digests was not already looked at.
- **One span per scrape round**, and only when more than 3 s of the step
  are left:
  1. fetch the peer's presence bits for that span;
  2. pick the series where the peer has a slot that we lack;
  3. fetch their entries, 100 series per request;
  4. write the slots we lacked as a *patch* window file of that span.
- **Sealing again.** `maintain` merges the old segment and the patches into
  a new segment. The old segment is read first, and the patch slots are
  exactly the empty ones, so nothing already there is replaced. Sealing also
  writes the aggregates one level up again; when the span above is sealed
  already, it is sealed again too. A segment that cannot be read is never
  replaced: the patch waits and `write_errors` grows.
- Repeated passes converge: A takes what B has and A lacks, B takes what A
  has and B lacks. After that both have the same slots and the same digests,
  and a pass queues nothing.

Only level 0 is repaired; the 30 s level follows from it. A span is
repaired once it is sealed on both sides: at the earliest 2 h after its
start with the default levels. Gaps in the open span are not filled until
then.

## Settings (`ringstore run`)

| Flag | Default | Meaning |
|---|---|---|
| `--peers=HOST:PORT,...` | none | fixed peers |
| `--peer-dns=NAME:PORT` | none | a name whose A records are the peers (a headless Service); resolved at every pass |
| `--self-ip=IP` | `$POD_IP` | our own address, left out of the peers |
| `--peer-server-name=NAME` | `ringstore` | the name the peers' certificates must carry |
| `--repair-every=SECONDS` | 300 | time between passes |

Repair is on when `--peers` or `--peer-dns` is given. It needs `--tls-ca`,
`--tls-cert` and `--tls-key`: the same mTLS identity serves the read API and
calls the peers. The certificate must allow both server and client use
(`extendedKeyUsage=serverAuth,clientAuth`). A change of these flags needs a
restart.

Counters in the stats line: `repair_passes`, `repair_queue`,
`repair_spans_checked`, `repair_spans_repaired`, `repair_slots_filled`,
`repair_series_added`, `repair_errors`.

## Wire format

All requests are `GET` over mutual TLS. The answers are `text/plain`,
chunked, one item per line. Hashes, bits and entries are written in
lower-case hex.

| Request | Answer lines |
|---|---|
| `/v1/repair/spans?level=0` | `<first slot> <digest>` per sealed segment |
| `/v1/repair/presence?level=0&span=S` | `<key hash> <bits>` per series; slot i is bit i mod 8 of byte i div 8 |
| `/v1/repair/fetch?level=0&span=S&keys=H,H,...` | `<key hash> <entry> <key>`: the segment entry as stored (zstd), then the key with its fields separated by tabs |

- A level other than 0, a bad span, a key hash that is not 16 hex
  characters, or more than 100 keys: `400`.
- A digest of 0 means "not recorded". Segments sealed before the digest
  existed have 0, and they are always compared slot by slot.
- The repairing side checks that every fetched key hashes to the hash given
  with it, and that every entry holds exactly one level-0 span. Otherwise it
  stops the span with an error. Patches written before the error stay, and
  they hold only slots that were empty.

## What was run (2026-12-08)

- Run: `tests/t_repair.nim`, 8 cases, all passed (`build/t_repair.xml`):
  - digests that do not depend on ids or values;
  - A filled from B with every own value kept;
  - a whole missing span, and a series A never had;
  - level-1 aggregates rebuilt after a repair;
  - both sides converging, after which a pass queues nothing;
  - a span not asked for again while its digests stay the same;
  - a forged key refused;
  - a broken segment never replaced;
  - retention and the open span not queued;
  - the same repair over mTLS through the read server, including the `400`
    answers.
- Not run: two replicas in the cluster or in Pods, `--peer-dns` against a
  headless Service, the repair step inside the 8 MiB / 100 mCPU limits,
  5 000 series, and a replica that starts empty and pulls a week of spans.
