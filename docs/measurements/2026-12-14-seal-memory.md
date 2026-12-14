# Memory peak of writing a window and sealing a span

Kind: measurement record. Run on 2026-12-14 on one development machine (Linux 6.8, Nim 2.4.0, `-d:release --mm:orc -d:useMalloc`, the flags of the shipped binary), **not in a cluster**.

## Question

The peak of memory (`hwm_kib` in the stats line) of a replica rises late: in a cluster it stayed near 8.5-8.9 MiB for the first hour and went up by 2.5-3 MiB when the first two-hour span was sealed. Which part of writing a window file or sealing a span costs memory?

## Method

`tools/seal_mem.nim`: 7 200 series (keys about 90 bytes), a window of 6 slots (the default), 720 slots of one span written with a flush at each window end, `VmHWM` reset with `/proc/self/clear_refs` before each flush. The number is the rise of the peak above the size of the process just before the flush. One run of each build; the numbers move by some tens of KiB from run to run.

Old: the writer of a file kept the whole index (24 bytes a series) and all keys in memory until the end, a scrub read all keys of a file into a list of strings, and every open file of a seal had a 4 KiB key buffer (120 files for a span of 120 windows).

New: the index and the keys go to side files and are copied in at the end; a scrub hashes the keys in place; the key buffer of a file is 1 KiB.

## Result

| Flush | Old | New |
|---|---|---|
| first window | 2 000 KiB | 480 KiB |
| second window | 1 208 KiB | 436 KiB |
| the flush that seals the span | 744 KiB | 240 KiB |

## What the side files cost in writes

Same run (7 200 series, 6 slots per window, one span, a local disk), counted by
`/proc/self/io` in `tools/seal_mem.nim` and, for the whole run, by `strace -c`
(run on 2026-12-14; HEAD = the code before the change):

| | before | after |
|---|---|---|
| first window flush: `write` calls | 12 | 103 |
| first window flush: bytes given to `write` | 859 KiB | 1 579 KiB |
| flush that seals the span: `write` calls | 587 | 854 |
| flush that seals the span: bytes given to `write` | 11 404 KiB | 13 561 KiB |
| whole run: `write` calls | 2 020 | 13 116 |
| whole run: `fdatasync` / `fsync` / `rename` | 122 / 122 / 122 | 122 / 122 / 122 |
| whole run: `unlink` | 122 | 366 |

The index and the keys are written twice (to the side file, then into the table),
so a window file costs about 0.7 MiB more of `write` for 7 200 series, and a flush
of a window makes more calls of 16 KiB each instead of a few large ones. The
number of `fdatasync` is the same: the side files are closed without a sync, the
table is synced once. Each table also makes two more `unlink`. The `write` calls go
to the page cache, so what the disk sees is the write-back of the kernel, not the
calls; the numbers show no spike of small writes (each call is 16 KiB), but the
write-back on a real disk was **not measured**.

## What it does not show

- In a cluster the rise at the first seal was larger (2.5-3 MiB) than the old build shows here (0.75 MiB). The difference is **not explained**: longer keys, the zstd contexts, the other threads and the repair running at the same time are candidates. The new build has to be read in a cluster for more than 80 minutes (the first seal comes at the end of a two-hour span) before this is called fixed. **Not run.**
- One run each, one machine, one key shape. The saving grows with the number of series and with the length of the keys.
- `peak_over_before` is a measure of the rise, not of the size of a replica; the RSS after the run is in the output of the tool.

## Reading the peak by phase in a cluster

The `stats` line has `peak_round_kib`, `peak_window_kib`, `peak_seal_kib`, `peak_scrub_kib`, `peak_repair_plan_kib` and `peak_repair_work_kib` ([../../src/ringstore/peak.nim](../../src/ringstore/peak.nim), CHANGELOG): the largest rise of `VmHWM` above the size of the process at the start of the phase, since the start. Before the first span is sealed `peak_seal_kib` is small; read it after the first seal (more than 80 minutes). The number is for the whole process, so a phase that runs while the server or the events thread allocates shows their memory too; a phase that is the largest by a wide margin is the one to look into. `-1` means `/proc/self/clear_refs` could not be written. **Not run in a cluster.**
