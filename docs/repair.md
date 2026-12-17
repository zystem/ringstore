# Replica repair

Kind: explanation, with the wire format as a reference at the end.

Every replica scrapes the kubelets on its own. When a replica misses
scrapes (a restart, a slow round, a node it could not reach), it fills the
gaps from another replica. It does the same for the owners of pods (see
[lanes.md](lanes.md)). It only fills what is **empty**: a value it has
stays, even when the peer has a different value for that slot (the
replicas scrape at slightly different moments, so their values differ).
No replica is the source of truth, so no replica is a single point of failure.

## How it works

- **Units.** Repair works on units. A unit is a range of level-0 slots
  that one file covers:
  - a sealed span (720 slots, 2 h by default);
  - or a window of the open span (`--window-slots`, 6 slots = 1 min by
    default).

  The patches written into a unit belong to it.
- **Names.** A series is named by the FNV-1a 64 hash of its key, in the
  files and on the wire (see [format.md](format.md)).
- **Digest.** Every window file and sealed segment records a *presence
  digest* in its header. For each series a hash is made of the key hash and
  the bits of its filled slots, and the digest is the sum of these hashes
  plus a hash of the file's owner table. Values do not count, and neither
  does order. Replicas with the same slots and owners have the same digest.
  When a range is more than one file (a window and its patch, or another
  window size on the peer), its digest is computed by merging the files.
- **When.** A pass asks each peer for its units. It runs in the scrape
  round right after each window is flushed (so once a minute), and at
  least every `--repair-every` seconds. A unit is queued when all of these
  hold:
  - we have flushed that range already;
  - it is not past retention;
  - its digest differs from ours over the same range;
  - this pair of digests was not already looked at.
- **What.** Queued units are repaired newest first, as many per round as
  fit while more than 3 s of the step are left. For each unit:
  1. fetch the peer's presence bits and owner records;
  2. pick the series where the peer has a slot that we lack;
  3. fetch those series, 100 per request;
  4. write the slots and the owners we lacked as a *patch* window file of
     that range.
- **Merging.** A patch of a window stays until its span is sealed, and then
  it is merged like any window. A patch of a sealed span makes `maintain`
  seal the span again, from the old segment and the patch. The old segment
  is read first, and the patch holds only slots that were empty, so nothing
  is replaced. Sealing also writes the aggregates and the owners one level
  up again. A segment that cannot be read is never replaced: the patch
  waits and `write_errors` grows.
- **Corrupt files.** A file of ours that fails a checksum is moved aside
  as `<name>.bad` (see [format.md](format.md#checks)). Its range is then
  empty here, its digest differs from the peer's, and the range is
  repaired like any gap.
- **Memory.** A replica remembers, per peer, the units it has looked at
  (the two digests last seen). It forgets a unit when the peer stops
  listing it (a window merged into a sealed span, a span past retention),
  so what it keeps is about as long as the peer's list of units.
- **Convergence.** Repeated passes converge: A takes what B has and A lacks,
  B takes what A has and B lacks. After that the digests match and a pass
  queues nothing.

**Delay.** A gap waits at most one window until its window is flushed, then
one scrape round (10 s) for the pass, plus the time the peer needs to flush
the same window. With the defaults that is up to about 1 min 20 s. The
delay measured on the home cluster is under [What was run](#what-was-run).

Only level 0 is repaired. The 30 s level follows from it when a span is
sealed.

## Settings (`ringstore run`)

| Flag | Default | Meaning |
|---|---|---|
| `--window-slots=N` | 6 (1 min) | slots per window file; the unit of repair in the open span |
| `--peers=HOST:PORT,...` | none | fixed peers |
| `--peer-dns=NAME:PORT` | none | a name whose A records are the peers (a headless Service); resolved at every pass |
| `--self-ip=IP` | `$POD_IP` | our own address, left out of the peers |
| `--peer-server-name=NAME` | `ringstore` | the name the peers' certificates must carry |
| `--repair-every=SECONDS` | 60 | the longest time between passes |
| `--ready-window=SECONDS`, `--ready-grace=SECONDS` | 600, 180 | when a replica counts as caught up: see [readiness.md](readiness.md) |

Repair is on when `--peers` or `--peer-dns` is given. It needs `--tls-ca`,
`--tls-cert` and `--tls-key`: the same mTLS identity serves the read API and
calls the peers. The certificate must allow both server and client use
(`extendedKeyUsage=serverAuth,clientAuth`). A change of these flags needs a
restart. Replicas with different `--window-slots` still repair each other,
but every pass then computes digests by merging files, which costs more CPU.

Counters in the stats line: `repair_passes`, `repair_queue`,
`repair_units_checked`, `repair_units_repaired`, `repair_slots_filled`,
`repair_series_added`, `repair_owners_added`, `repair_errors`, `repair_deferred`,
`repair_timeouts`, `repair_req_ms_max`, `repair_filled_kinds`, `rate_repeated`. `repair_errors` counts faults only. A call that
ended because the step had no time left (the step ends 1 s before the next one) is not a
fault: it is counted in `repair_deferred` and is not logged, and the pass goes on in the
next step. A request to a peer that was cut off by that deadline (usually a peer that was
busy with another replica) is counted in `repair_timeouts` as well as in `repair_deferred`.
`repair_req_ms_max` is the longest request to a peer since the previous stats line, in ms.
`repair_filled_kinds` is the slots filled so far by kind of series (`kind:n,kind:n`, or `none`; the kinds
are the first part of the key, for example `ccpu`, `crate`, `pmem`). `rate_repeated` is how many times the
kubelet showed the same observation again since the start: such a value gives no rate and its slot stays
empty, and replicas that scrape a moment apart can differ in which slots stay empty, so a part of the
repair is expected.
Before these counters (up to 0.3.0) such a call was counted in `repair_errors` and logged as
`repair: ...: no time left in this step`.
`repair_series_added` counts, per repaired unit, the series that unit had
none of before; one series missing from 12 units counts 12.

## Wire format

All requests are `GET` over mutual TLS. The answers are `text/plain`,
chunked, one item per line. Hashes, bits and entries are written in
lower-case hex.

| Request | Answer lines |
|---|---|
| `/v1/repair/units?level=0` | `<first slot> <slots> <digest>` per unit |
| `/v1/repair/presence?level=0&first=F&slots=N` | `<key hash> <bits>` per series (slot i is bit i mod 8 of byte i div 8), then `owner <namespace> <pod> <kind> <name>` per owner record |
| `/v1/repair/fetch?level=0&first=F&slots=N&keys=H,H,...` | `<key hash> <entry> <key>`: the series over the range (one block, zstd), then the key with its fields separated by tabs |

- A level other than 0, `slots` outside 1–1024, a key hash that is not 16
  hex characters, or more than 100 keys: `400`.
- A digest of 0 means "nothing there".
- The repairing side checks that every fetched key hashes to the hash given
  with it, and that every entry covers exactly the range. Otherwise it stops
  the unit with an error. Patches written before the error stay, and they
  hold only what was empty.

## What was run

**Tests (2026-12-09, format 2).** `tests/t_repair.nim`, 12 cases, all
passed through `tools/ci.py`. The cases cover:

- digests that do not depend on the order of series or on values;
- a window file's recorded digest equal to the merged one;
- A filled from B, sealed spans and windows of the open span, with every
  own value kept;
- a whole missing span, and a series A never had;
- level-1 aggregates rebuilt after a repair;
- owners carried with the units, up to level 1, and the same lanes on both
  replicas;
- both sides converging, after which a pass queues nothing;
- replicas with different `--window-slots` converging;
- a unit not asked for again while its digests stay the same;
- a forged key refused;
- a segment that cannot be opened never replaced;
- a corrupt segment moved aside and filled again from the peer;
- units past retention, and units not flushed here, not queued;
- the same repair over mTLS, including the `400` answers.

**Two replicas on the home cluster (2026-12-09).**

- Setup:
  - two processes on the developer machine, each scraping the 6 nodes
    itself and repairing the other over mTLS through `--peers`;
  - replica A ran under `MemoryMax=8M` and `CPUQuota=10%`
    (`tools/measure.py`), with `--window-slots=6`;
  - A was stopped with `SIGSTOP` from 150 s to 240 s, so it missed 9
    scrape rounds;
  - the run lasted 480 s.
- Results:

  | What | Result |
  |---|---|
  | A's repair after it woke | 2 units at +19 s, the third (the window A woke in, flushed at the next minute) at +69 s |
  | slots filled in A | 4 086 = 9 rounds × 454 series |
  | slots B has and A lacks, after the run | 0 of 22 246; and 0 the other way |
  | owners | 94 on each replica, equal; node views of `pmem` equal on all 6 nodes |
  | A: anonymous memory max, cgroup peak | 1.09 MiB, 3.4 MiB; no OOM |
  | A: CPU average, throttled periods | 0.49 m, 1 |

- What this run found:
  - While A was stopped, B's requests to A waited for the 10 s socket
    timeout, which can cost B a scrape round. Requests to peers now end
    1 s before the next step (the timeout is per socket operation). A second
    run of 330 s, with A stopped from 100 s to 190 s, checked the fix:
    - B kept every one of its scrape rounds while A was stopped (450–454
      series in every slot; the 4 missing in 3 slots are pods that were
      replaced);
    - B logged one repair error and no late samples;
    - A was filled again, 4 078 slots and 95 owners: 0 slots that B has and
      A lacks, owners equal, node views equal.
  - After 90 s stopped, A's keep-alive connection to the API server had
    been closed, and A counted one scrape error before it reconnected.
    `tools/measure.py` therefore marked `no_scrape_errors` as failed. This
    comes from stopping the process, not from repair.

**Format 2 on the home cluster (2026-12-09).** The second run repeated
with format 2: 330 s, A stopped from 100 s to 190 s, A under
`MemoryMax=8M` and `CPUQuota=10%`.

| What | Result |
|---|---|
| A's repair after it woke | at +19 s and +59 s: 2 units, 4 050 slots = 9 rounds × 450 series, 93 owners |
| slots B has and A lacks, after the run | 0 of 15 300; and 0 the other way |
| owners, node views | 93 on each replica, equal; equal on all 6 nodes |
| whole-file checks | 27 files on A, 15 on B; 0 corrupt |
| A: anonymous memory max, cgroup peak | 1.21 MiB, 3.66 MiB; no OOM |
| A: CPU average, throttled periods | 0.44 m, 0 |

B logged 2 repair errors while A was stopped. A counted 1 scrape error after
it woke (the stale keep-alive, as in the first run).

**Not run:** replicas in Pods, `--peer-dns` against a headless Service,
5 000 series, a replica that starts empty and pulls a week of units.
