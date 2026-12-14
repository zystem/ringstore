# Data files (format 2)

Kind: reference. Why repair works the way it does: [repair.md](repair.md).

A data directory (`--data`) holds one directory per level. Every file in
them **describes itself**: it holds its series, their keys and the owners
of their pods. There is no other file in the data directory. A file can be
read, merged, checked or copied with nothing beside it.

## Files

| Path | What |
|---|---|
| `l<N>/w-<first>-<stamp>.rw` | window file: a window of the open span, a repair patch, or the aggregates of a sealed span of the level below; entries not compressed |
| `l<N>/s-<first>.rs` | sealed segment: one span of level N; entries compressed with zstd |
| `l<N>/*.tmp` | a file being written; renamed into place when it is complete and synced |
| `l<N>/*.tmp.i`, `*.tmp.k` | the index and the keys of that file, written aside while it is made (so memory does not grow with the series) and copied into it at the end; all three are removed when the store opens, if a crash left them |
| `l<N>/*.bad` | a file that failed a check, moved aside; never read; deleted with the data of its time (retention) |

`<first>` is the first slot of the file (unix seconds / step of the level).
`<stamp>` is the write time in nanoseconds; of two files of the same window,
the later one wins per slot.

Format 1 (until 2026-12-09) had a `keys.log` and local ids.
`ringstore run` refuses a data directory that holds `keys.log`: move it away
and start empty. Replica repair fills the new directory from a peer.

### The log of terminations

`events/ev-YYYYMMDD.txt` (see [read-api.md](read-api.md)): one file per UTC day of the hour of
the termination. Text: the line `ringstore-events 1`, one record per line sorted by id, 19 fields by tab (kind,
reason, reason text, exit code, namespace, pod, uid, container, node, hour, first, last, count, missed, restart count,
working set, memory limit, memory request, qos; `-` is empty; the numbers for kind, reason and qos are the
positions in the tables of `src/ringstore/events.nim`, which never change), then `end COUNT CRC32C` with the count
of the records and the CRC-32C of everything before that line, in hex. A file is rewritten whole (temporary file,
`fdatasync`, rename). A file that does not check is moved aside as `.bad` and read as empty; repair brings the day
back from a peer by the digest, which is that CRC. Deleted day by day after `--event-retention`.

## Layout

Little endian. Offsets are from the start of the file.

| Part | Size | Fields |
|---|---|---|
| header | 32 B | magic `RSWIN002` (window) or `RSSEG002` (segment); i64 first slot; u32 step (seconds); u32 slots; u64 presence digest |
| entries | | one per series, in index order: u8 block count, then per block u32 length and a codec block. Level 0: one block. Higher levels: five (last, min, max, avg, count), or four in a file written before the count (0.1.1 and earlier), where the count is unknown. Compressed with zstd in a segment. |
| index | count × 24 B | u64 key hash; u32 entry offset; u32 entry length; u32 CRC-32C of the entry; u32 key offset in the key section. Sorted by key hash, no hash twice. |
| keys | | per index entry, in index order: u16 length, key |
| owners | | owner table: records sorted by pod, each u16 length and `namespace \x1f pod \x1f kind \x1f name` |
| footer | 56 B | u64 index offset; u32 count; u64 key offset; u32 key length; u64 owner offset; u32 owner length; u32 CRC-32C of the index, of the keys, of the owners; u32 CRC-32C of the header and the footer before this field; 4 B tag (`RSWE`, `RSSE`) |

- **Key**: `metric \x1f node \x1f namespace \x1f pod \x1f container`; the
  metric is `ccpu`, `cmem`, `pcpu`, `pmem`, `ncpu` or `nmem`. At most
  65 535 bytes.
- **Key hash**: FNV-1a 64 of the key. It names a series in the files and on
  the wire of replica repair, the same on every replica.
- **Presence digest**: the sum over the series of a hash of (key hash, bits
  of the filled slots), plus a hash of the owner table. Values do not count.
  Never 0 in a file (0 means "nothing there" on the wire).

## Checks

| When | What is checked |
|---|---|
| a file is opened | the structure (sizes and offsets in the footer) and the header CRC |
| an entry is read | its CRC |
| a key is read | that it hashes to the key hash of its index entry |
| an owner table is read | its CRC |
| before a span is sealed | the whole file (below), for every file of the span |
| `scrub`, after every flush of a window | whole files, the ones after those checked last, until 4 MiB were read; the next flush goes on from there, and after the last file it starts again |

A whole-file check reads every part: header, index order and CRC, every
entry's CRC, every key against its hash, the key CRC and the owner CRC.

**What happens on a failure.**

- **Corrupt** (a check failed): the file is renamed to `<name>.bad` and
  `corrupt_files` grows. Its range is then empty here, so its digest
  differs from a peer's, and replica repair fills it again. With no peer,
  the data of that file is lost; the `.bad` file stays for a look until its
  time is past retention.
- **Cannot be read** (an I/O error, a file that cannot be opened): nothing
  is moved and nothing is replaced. `write_errors` grows, and the seal is
  tried again at the next flush.
- **Reads of the API** (`/v1/range`, `/v1/workload`, `/v1/node`,
  `/v1/series`) leave such a file out; they do not move it. A series of
  that file then has a gap there, never a wrong value.

**Two keys with one hash.** FNV-1a 64 is not a cryptographic hash. When a
new key of the head window has the hash of another key in it, its samples
are dropped and `dropped` grows. When files that are merged have one hash
under two keys, the first file's key stays and the other entry is dropped.
A read by key compares the whole key, so it never returns another key's
values. Not tested: no pair of keys with one FNV-1a 64 hash is known to us.

## Counters in the stats line

| Counter | Meaning |
|---|---|
| `series` | series in the head window (the one being filled) |
| `dropped` | samples or entries dropped: a key longer than 65 535 bytes, or a key whose hash another key has |
| `corrupt_files` | files moved aside as `.bad` |
| `verified_files`, `bytes_verified` | files and bytes that passed a whole-file check |
| `write_errors` | files that could not be written, or read for a seal |
| `events`, `event_seen` | records written (new or changed), and records the watch gave |
| `event_relists`, `event_errors` | full lists of the pods (the first, and after a watch that expired or kept failing), and errors of the watch or of a file |
| `event_corrupt_files`, `event_repaired` | day files moved aside, and records taken from a peer |

## What was run

**Tests (2026-12-09).** `tools/ci.py`: 4 programs, 52 cases, all passed.
`tests/t_core.nim` covers the format:

- the CRC-32C check value of `123456789`;
- a file read with nothing beside it (keys and owners from the file);
- a directory of format 1 refused;
- a good file passing the whole check;
- one flipped byte found in each part: header (first slot, digest), an
  entry, the index, the keys, the owners and the footer;
- a corrupt file left out of reads (its series has no points, not wrong
  ones) and moved aside by `scrub`;
- a corrupt window moved aside when its span is sealed, the other windows
  sealed.

`tests/t_repair.nim` covers a corrupt segment moved aside and filled again
from the peer, and a segment that cannot be opened (a symbolic link loop)
never replaced.

**Not run:** a disk that returns I/O errors; two keys with one hash; the
time `scrub` needs for all the files of 7 days and 30 days. Not measured,
only estimated: in the run of 2026-12-08
([measurements](measurements/2026-12-08-prototype.md)), a sealed level-0
span of about 450 series took about 120 KB. At 4 MiB per flush, the 84
level-0 segments of a week (about 10 MB) are checked in a few minutes.
