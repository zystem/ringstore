# Memory of the replica port with 3 workers and a probe listener

Kind: measurement record. Run on 2026-12-16 on one development machine (Linux 6.8, Nim 2.4.0, `-d:release --mm:orc -d:useMalloc`), **not in a cluster**. The build that ships is static with musl ([static.md](../static.md)), so the table is from that build; a glibc build is mentioned below.

## Question

`--workers=3` and `--ready-port` add three threads to the process (the replica port is served by 3 threads, the probe by one). What do they cost in memory, idle and under load?

## Method

`tools/port_mem.nim`: the server runs as a process of its own (so the clients are not in the numbers) with 3 000 series (18 slots, 3 windows). Then 1 or 3 client threads read `/v1/series` 200 times each (a list of 3 000 keys, about 300 KiB a reply). The numbers are `VmRSS` and `VmHWM` of the server process from `/proc/PID/status`. One run of each configuration.

## Result (musl, static)

| Configuration | idle RSS | RSS after load | peak (`VmHWM`) after load |
|---|---|---|---|
| 1 worker, no probe listener, 1 client | 796 KiB | 1 288 KiB | 2 352 KiB |
| 3 workers + probe listener, 1 client | 892 KiB | 1 424 KiB | 2 628 KiB |
| 1 worker, no probe listener, 3 clients | 796 KiB | 1 288 KiB | 2 680 KiB |
| 3 workers + probe listener, 3 clients | 892 KiB | 1 484 KiB | 3 720 KiB |

The threads cost about 0.1 MiB idle and 0.2 MiB of RSS after the load. The peak is 0.3 MiB higher with one client and **1.0 MiB higher with three clients at once**: three replies are built at the same time, where one worker made them one after the other. The extra peak is bounded by `--workers` times the largest reply; with `--workers=1` it is the old behaviour.

## What it does not show

- One run each, one machine, one request shape. The requests of a peer's repair (`/v1/repair/*`) and the read API of ranges have other sizes; the replicas of a cluster have more series.
- A glibc build (not the shipped one) with `-d:useMalloc` keeps a heap arena for each thread: with 3 workers the peak was 6.3-7.4 MiB against 4.3-4.8 MiB with one, and `MALLOC_ARENA_MAX=1` brought it back to 4.6-5.9 MiB. Only the musl numbers apply to the image.
- The size of a replica in a cluster with 3 workers was **not measured**; read `hwm_kib` and `peak_*_kib` there after the change ([2026-12-14-seal-memory.md](2026-12-14-seal-memory.md)).
