# Prototype measurement, 2026-12-08

What ran, on what, and what it showed. Explanation page; numbers from
`tools/measure.py` (JUnit XML in `build/measure-15m.xml`, not kept in git).

## Setup

- Binary: `build/ringstore`, Nim 2.4.0, `-d:release --mm:orc -d:useMalloc`,
  dynamic glibc and `libzstd.so.1` (1.5.5). TLS: BearSSL from the zystem fork
  through nim-bearssl `tls13` (33b8f42), full-duplex record buffer.
- Run: `ringstore run --step=10 --window-slots=30 --pages=24 --duration=900`
  against the home cluster (6 nodes, through the API server with a client
  certificate), kubelet `/metrics/resource` through the API server proxy.
- Limits: transient systemd user service, cgroup v2, `MemoryMax=8M`,
  `MemorySwapMax=0`, `CPUQuota=10%` (100 mCPU). Host: the developer machine,
  Linux 6.8.

## Result (15 minutes)

| Check | Result |
|---|---|
| limits applied (`memory.max`, `cpu.max`) | ok: 8388608, `10000 100000` |
| ran to the end, exit 0 | ok |
| no OOM kill | ok: `oom_kill=0` |
| CPU: average ≤ 100 m, throttled ≤ 1 % of periods | ok: 0.33 m average, 4 of 440 periods |
| no scrape or write errors | ok |

| Number | Value |
|---|---|
| cgroup `memory.peak` | 8.2 MiB (at the limit) |
| anonymous memory, max | 1.0 MiB |
| file pages (binary, libraries, written pages), max | 5.5 MiB |
| `memory.events max` (limit reached, page cache reclaimed) | 38 |
| process RSS (includes shared library pages) | 4.2 MiB |
| TLS state, allocated once | 42 KiB |
| zstd contexts | 126 KiB |
| series, samples | 450, 40 950 (late 0) |
| one scrape round of 6 nodes, max | 0.77 s wall |
| one flush of 450 series, max | 181 ms wall |
| negotiated TLS | 1.3, one connection for the whole run |

## What this means

- The process itself needs about 1 MiB of anonymous memory. The cgroup is
  full because written pages stay in the page cache until the kernel
  reclaims them (`memory.events max=38`). No OOM, but every flush now runs
  against reclaim, and the 4 throttled periods line up with flushes and the
  first TLS handshake.
- Disk use is poor: 4.4 MiB for 40 950 points. Every series has a 4 KiB header
  and 4 KiB pages, while a full 1024-slot block compresses to about 0.7 KiB
  (see `bench/`). The page layout has to change before disk numbers mean
  anything.

## Not run

- More than 450 series (the 5 000-series target), a step of 30 s, runs longer
  than 15 minutes, a static musl binary, a run inside a Pod, the replication
  and repair path (not written yet), queries.

# Second layout: spans, window files, writes out of the page cache

Same machine, same cluster, same limits, run on 2026-12-08 after the change
to time spans (window files merged into one segment per span) with
`fdatasync` + `posix_fadvise(DONTNEED)` after every file.

| | A: step 10 s, 15 min | B: step 2 s, 41 min (one span sealed) |
|---|---|---|
| all five checks | ok | ok |
| cgroup `memory.peak` | 1.6 MiB | 1.9 MiB |
| anonymous memory, max | 0.84 MiB | 0.95 MiB |
| file pages, max | 0.12 MiB | 0.06 MiB |
| `memory.events max` | 0 | 0 |
| CPU average | 0.27 m | 0.95 m |
| throttled periods | 1 of 449 | 0 of 3977 |
| samples, late | 38 696, 0 | 547 144, 0 |
| scrape round of 6 nodes, max | 0.48 s | 1.8 s |
| disk per point | 3.7 B (window files only, nothing sealed yet) | 0.58 B (sealed) |

The page cache no longer fills the cgroup. B scrapes five times as often as
needed (kubelet refreshes its values about every 12 s, measured on one
container), so its many repeated values make its bytes per point lower than a
10 s run will see.

Not run: the levels (10 s / 30 s), the read API under load, 5 000 series.

# Levels and the read API

Same machine, cluster and limits, run on 2026-12-08. Levels 10 s / 30 s scaled
down to a 1 s / 3 s step so that spans get sealed within an hour (level 0 span
720 slots = 12 min, level 1 span 960 slots = 48 min). The read API served on
port 18443 with mutual TLS (a throwaway test CA).

| | C: 61 min, levels | D: 5 min on a copy of C's data, with queries |
|---|---|---|
| all five checks | ok | ok |
| cgroup `memory.peak` | 3.9 MiB | 3.4 MiB |
| anonymous memory, max | 1.2 MiB | 1.2 MiB |
| file pages, max | 1.0 MiB | 1.1 MiB |
| `memory.events max` | 0 | 0 |
| CPU average | 1.17 m | 2.22 m |
| throttled periods | 19 of 7302 | 4 of 709 |
| samples, late | 874 278, 0 | (continues C), 0 |
| scrape round of 6 nodes, max | 3.5 s | — |
| flush of a window, max | 7 ms | — |
| sealed | 5 level-0 spans, 1 level-1 span | — |

Disk after C: sealed level-0 segments 0.61 MB, open level-0 windows 0.41 MB,
level 1 (one segment and two windows of four aggregates) 1.72 MB, `keys.log`
32 KB; 3.24 bytes per raw point in all. Level 1 is the largest part because its
open windows are not compressed and hold four values per slot.

Checks of the data (not part of the XML, run by hand after C):

- Level 1 against level 0, 10 series, 10 370 buckets of 3 s: `last`, `min`,
  `max` and `avg` all equal to the values computed from level 0; 0 mismatches.
- A scrape round of 6 nodes takes about 1.9 s, so at a 1 s step about half of
  the level-0 slots stay empty (1 943 points in 3 659 s for one series). At the
  real 10 s step this does not happen (round max 0.48 s in A).

Queries in D, every 10 s with curl and a client certificate, 24 of each, all
`200`:

| Path | Bytes | Time, median / max |
|---|---|---|
| `/v1/series` (450 keys) | 29 828 | 46 / 49 ms |
| `/v1/range`, last hour, level 0 | 42 631 – 43 005 | 48 / 54 ms |
| `/v1/range`, last hour, level 1, `agg=max` | 21 963 – 27 014 | 46 / 49 ms |

The times include the TLS 1.3 handshake of a new connection per request.

Not run: queries during C (the query loop failed to start: a relative output
path in another directory), retention deletes (`deleted_segments=0`: an hour
is shorter than any retention), a real 10 s / 30 s run of a week, 5 000
series, replica repair, a static musl binary, a run inside a Pod.
