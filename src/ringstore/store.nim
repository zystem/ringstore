## Slot store, time-partitioned, with levels.
##
## Level 0 holds the scraped values at the base step (10 s by default); each
## further level holds five aggregates per slot (last, min, max, avg and the count of the raw slots that held a
## value; a file from before the count has four) at a
## coarser step (30 s by default). Every level cuts time into spans (720 × 10 s
## = 2 h and 960 × 30 s = 8 h by default; a span of a level holds whole spans
## of the level below). While a span is open it is written as window files;
## when it is over, its window files are merged into one sealed segment with
## one zstd entry per series, and the aggregates of the span go to the next
## level as one window file. Old segments are deleted whole (retention per
## level). Every file is written once to a temporary name, synced, dropped
## from the page cache and renamed, so our own writes do not fill the memory
## cgroup.
##
## Every file describes itself (format 2): it holds the keys of its series
## and the owners of their pods, so it can be read, merged and copied with
## nothing else. Series are named by the FNV-1a 64 hash of their key, the
## same on every replica. There is no store-wide key log and no local id.
##
## Files:
##   l<N>/w-<first>-<stamp>.rw     window file (entries not compressed)
##   l<N>/s-<first>.rs             sealed segment (entries zstd-compressed)
##   *.bad                         a file that failed its checksums, moved
##                                 aside (see `quarantine`); never read
##
## Layout of a window or segment file, little endian:
##   header  32 B   magic (RSWIN002 / RSSEG002), i64 first slot, u32 step,
##                  u32 slots, u64 presence digest
##   entries        one per series: u8 block count, then per block u32
##                  length and a codec block (level 0: one block; other
##                  levels: last, min, max, avg); zstd in a segment
##   index          count × 24 B: u64 key hash, u32 entry offset, u32 entry
##                  length, u32 CRC32C of the entry, u32 key offset in the
##                  key section; sorted by key hash, no hash twice
##   keys           per index entry, in index order: u16 length, key
##   owners         the owner table of the pods the file holds series of
##                  (owners.nim), not compressed
##   footer  56 B   u64 index offset, u32 count, u64 key offset, u32 key
##                  length, u64 owner offset, u32 owner length, u32 CRC32C
##                  of the index, of the keys and of the owners, u32 CRC32C
##                  of the header and the footer before it, 4 B tag
##
## Checks: opening a file checks the structure and the header CRC; every
## entry read checks its CRC; every key read checks that it hashes to its
## index hash; `verifyTable` checks everything. A file that fails is
## *corrupt*: it is moved aside as `<name>.bad` and its range is empty, so
## replica repair fills it from a peer. A file that cannot be read (an I/O
## error) is not corrupt and is never replaced.
##
## The presence digest of a file covers its series and its owner table
## (seriesDigest, ownersDigest); replicas with the same slots and owners
## have the same digest whatever their values.

import std/[algorithm, math, os, posix, sets, strutils, tables, times]
import codec, owners, peak
export peak

const
  WinMagic = "RSWIN002"
  SegMagic = "RSSEG002"
  OldMagics = ["RSWIN001", "RSSEG001"]
  HdrLen = 32
  FtrLen = 56
  IdxLen = 24
  AggNames* = ["last", "min", "max", "avg", "count"]
  CountAgg* = 4                         ## index of "count" in AggNames
  ScrubBudget* = 4 shl 20       ## bytes checked by `scrub` per flush

type
  LevelSpec* = object
    step*, spanSlots*, retentionSpans*: int   ## retention 0 = keep all
  Store* = object
    dir*: string
    windowSlots*: int
    levels*: seq[LevelSpec]
    window*: int64              ## first level-0 slot of the head window (0 = not started)
    # the head window; emptied at every flush
    ids: Table[string, int32]   ## key -> index in the head
    byHash: Table[uint64, int32]
    keys: seq[string]
    hashes: seq[uint64]
    headVals: seq[float64]      ## index * windowSlots + offset
    headMask: seq[uint64]
    owners: OwnerTable          ## pod -> owner, as last listed
    scrubAt: string             ## the path `scrub` checked last
    quarantined*: seq[string]   ## paths moved aside; the caller logs and clears
    hold*: HashSet[int64]       ## level-0 spans that `maintain` leaves alone: a repair of them is not finished
    late*, added*, dropped*, flushes*, sealedSpans*, writeErrors*,
      deletedSegments*, corruptFiles*, verifiedFiles*: int
    bytesWritten*, bytesVerified*: int64
    meter*: PeakMeter           ## the peak of memory by phase (peak.nim)
  CorruptFile* = object of IOError
    ## A file that is not what it says: bad structure or checksum.
    file*: string
  MissingFile* = object of IOError


proc bytesToString(b: openArray[byte]): string =
  ## A string with the bytes of `b`. A `cast[string]` of a slice of a seq makes a string with no room for the
  ## terminator that copying a string reads (found by AddressSanitizer: a read one byte past the buffer).
  result = newString(b.len)
  if b.len > 0: copyMem(addr result[0], unsafeAddr b[0], b.len)

proc defaultLevels*(step = 10, rawSeconds = 7 * 86400,
                    coarseSeconds = 30 * 86400): seq[LevelSpec] =
  ## 10 s for a week and 30 s for a month, by default.
  let s0 = LevelSpec(step: step, spanSlots: 720)
  let s1 = LevelSpec(step: step * 3, spanSlots: 960)
  result = @[s0, s1]
  result[0].retentionSpans = (rawSeconds + s0.step * s0.spanSlots - 1) div (s0.step * s0.spanSlots)
  result[1].retentionSpans = (coarseSeconds + s1.step * s1.spanSlots - 1) div (s1.step * s1.spanSlots)

proc corrupt(path, why: string): ref CorruptFile =
  result = newException(CorruptFile, why & " in " & path)
  result.file = path

# ---------------------------------------------------------------- small I/O

proc putU(buf: var seq[byte], v: uint64, n: int) =
  for i in 0 ..< n: buf.add byte((v shr (8 * i)) and 0xff)

proc getU(buf: openArray[byte], off, n: int): uint64 =
  for i in 0 ..< n: result = result or (uint64(buf[off + i]) shl (8 * i))

proc makeCrcTable(): array[256, uint32] =
  for i in 0 ..< 256:
    var c = uint32(i)
    for _ in 0 ..< 8:
      c = if (c and 1) != 0: (c shr 1) xor 0x82F63B78'u32 else: c shr 1
    result[i] = c

const crcTable = makeCrcTable()

proc crc32c*(data: openArray[byte], crc = 0'u32): uint32 =
  ## CRC-32C (Castagnoli); `crc` continues an earlier part.
  var c = not crc
  for b in data: c = crcTable[int((c xor uint32(b)) and 0xff)] xor (c shr 8)
  not c

proc writeAllFd(fd: cint, data: openArray[byte]): bool =
  var done = 0
  while done < data.len:
    let n = posix.write(fd, data[done].unsafeAddr, data.len - done)
    if n <= 0: return false
    done += n
  true

proc preadAll(fd: cint, buf: var openArray[byte], off: int64): bool =
  var done = 0
  while done < buf.len:
    let n = pread(fd, buf[done].addr, buf.len - done, Off(off + done))
    if n <= 0: return false
    done += n
  true

proc dropCache(fd: cint) =
  ## Written and synced data is not needed in memory any more.
  discard posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED)

type FileWriter = object
  fd: cint
  buf: seq[byte]
  pos: int64          ## bytes written so far (file offset of buf[0] + ...)
  ok: bool

proc openWriter(path: string): FileWriter =
  result.fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o640)
  result.ok = result.fd >= 0

proc add(w: var FileWriter, data: openArray[byte]) =
  for b in data: w.buf.add b
  w.pos += data.len
  if w.buf.len >= 16384:
    if not writeAllFd(w.fd, w.buf): w.ok = false
    w.buf.setLen 0

proc finish(w: var FileWriter): bool =
  if w.fd < 0: return false
  if w.buf.len > 0 and not writeAllFd(w.fd, w.buf): w.ok = false
  w.buf.setLen 0
  if fdatasync(w.fd) != 0: w.ok = false
  dropCache(w.fd)
  discard posix.close(w.fd)
  w.fd = -1
  w.ok

proc syncDir(dir: string): bool =
  ## Makes a rename or a create in `dir` durable. False when the folder cannot
  ## be opened or `fsync` fails: the change may then be lost in a crash, and
  ## the caller must not delete what the change replaces.
  let fd = posix.open(dir.cstring, O_RDONLY)
  if fd < 0: return false
  result = fsync(fd) == 0
  discard posix.close(fd)

# ---------------------------------------------------------------- hashes

proc keyHash*(key: string): uint64 =
  ## FNV-1a 64 of the key: names a series in files and across replicas.
  result = 0xcbf29ce484222325'u64
  for c in key: result = (result xor uint64(ord(c))) * 0x100000001b3'u64

proc keyHashBytes(key: openArray[byte]): uint64 =
  ## The same hash of key bytes that are not a string.
  result = 0xcbf29ce484222325'u64
  for c in key: result = (result xor uint64(c)) * 0x100000001b3'u64

proc mix64(x: uint64): uint64 =
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  z xor (z shr 31)

proc presenceBits*(present: openArray[bool]): seq[byte] =
  ## Slot i is bit i mod 8 of byte i div 8.
  result = newSeq[byte]((present.len + 7) div 8)
  for i, p in present:
    if p: result[i div 8] = result[i div 8] or byte(1 shl (i mod 8))

proc seriesDigest*(kh: uint64, bits: openArray[byte]): uint64 =
  ## The part of one series in a digest. A digest is the sum of these over
  ## its series, so it does not depend on their order.
  var h = kh
  for b in bits: h = mix64(h xor uint64(b))
  mix64(h xor uint64(bits.len))

proc ownersDigest*(t: OwnerTable): uint64 =
  ## The part of an owner table in a digest; does not depend on order.
  for k, o in t: result += mix64(keyHash(ownerRecord(k, o)) xor 0x6f776e657273'u64)

# ---------------------------------------------------------------- reading files

proc header(magic: string, first: int64, step, slots: int, digest: uint64): seq[byte] =
  for c in magic: result.add byte(c)
  result.putU(cast[uint64](first), 8)
  result.putU(uint64(step), 4)
  result.putU(uint64(slots), 4)
  result.putU(digest, 8)

type
  IdxEntry* = object
    hash*: uint64
    off*, len*, crc*, keyOff*: uint32
  TableFile* = object         ## an open window or segment file
    fd*: cint
    first*: int64
    digest*: uint64           ## presence digest
    step*, slots*, count*: int
    size: int64
    indexOff, keysOff, ownersOff: int64
    keysLen, ownersLen: int
    indexCrc, keysCrc, ownersCrc: uint32
    sealed*: bool
    path*: string

proc openTable*(path: string): TableFile =
  ## Opens a file and checks its structure and header CRC. Raises
  ## MissingFile when there is no such file, CorruptFile when it is not a
  ## good file of format 2, IOError when it cannot be read.
  result.path = path
  result.fd = posix.open(path.cstring, O_RDONLY)
  if result.fd < 0:
    let e = errno
    if e == ENOENT: raise newException(MissingFile, "no file " & path)
    raise newException(IOError, "cannot open " & path & ": " & $strerror(e))
  var ok = false
  defer:
    if not ok:
      discard posix.close(result.fd)
      result.fd = -1
  var st: Stat
  if fstat(result.fd, st) != 0: raise newException(IOError, "cannot stat " & path)
  let size = int64(st.st_size)
  result.size = size
  var h: array[HdrLen, byte]
  var f: array[FtrLen, byte]
  if size < HdrLen + FtrLen: raise corrupt(path, "short file")
  if not preadAll(result.fd, h, 0) or not preadAll(result.fd, f, size - FtrLen):
    raise newException(IOError, "cannot read " & path)
  let magic = bytesToString(h.toOpenArray(0, 7))
  if magic in OldMagics: raise corrupt(path, "format 1 (not read any more)")
  if magic != WinMagic and magic != SegMagic: raise corrupt(path, "bad magic")
  if crc32c(f.toOpenArray(0, 47), crc32c(h)) != uint32(getU(f, 48, 4)):
    raise corrupt(path, "bad header checksum")
  result.sealed = magic == SegMagic
  result.first = cast[int64](getU(h, 8, 8))
  result.step = int(getU(h, 16, 4))
  result.slots = int(getU(h, 20, 4))
  result.digest = getU(h, 24, 8)
  result.indexOff = int64(getU(f, 0, 8))
  result.count = int(getU(f, 8, 4))
  result.keysOff = int64(getU(f, 12, 8))
  result.keysLen = int(getU(f, 20, 4))
  result.ownersOff = int64(getU(f, 24, 8))
  result.ownersLen = int(getU(f, 32, 4))
  result.indexCrc = uint32(getU(f, 36, 4))
  result.keysCrc = uint32(getU(f, 40, 4))
  result.ownersCrc = uint32(getU(f, 44, 4))
  if result.step <= 0 or result.slots <= 0 or result.indexOff < HdrLen or
      result.indexOff + int64(result.count) * IdxLen != result.keysOff or
      result.keysOff + result.keysLen != result.ownersOff or
      result.ownersOff + result.ownersLen != size - FtrLen:
    raise corrupt(path, "bad footer")
  ok = true

proc close*(t: var TableFile) =
  if t.fd >= 0: discard posix.close(t.fd)
  t.fd = -1

proc parseIdx(buf: openArray[byte], o: int): IdxEntry =
  IdxEntry(hash: getU(buf, o, 8), off: uint32(getU(buf, o + 8, 4)),
           len: uint32(getU(buf, o + 12, 4)), crc: uint32(getU(buf, o + 16, 4)),
           keyOff: uint32(getU(buf, o + 20, 4)))

proc readPayload(t: TableFile, e: IdxEntry, buf: var seq[byte]) =
  ## The entry, its CRC checked.
  if int64(e.off) < HdrLen or int64(e.off) + int64(e.len) > t.indexOff:
    raise corrupt(t.path, "entry outside the file")
  buf.setLen int(e.len)
  if e.len > 0 and not preadAll(t.fd, buf, int64(e.off)):
    raise newException(IOError, "cannot read an entry of " & t.path)
  if crc32c(buf) != e.crc: raise corrupt(t.path, "bad entry checksum")

type KeyReader = object       ## reads keys of a file near one another
  buf: seq[byte]
  base: int64                 ## file offset of buf[0]

proc fillAt(t: TableFile, r: var KeyReader, at: int64, need: int) =
  let keysEnd = t.keysOff + t.keysLen
  let n = int(min(int64(max(need, 1024)), keysEnd - at))
  if n < need: raise corrupt(t.path, "key outside the key section")
  r.buf.setLen n
  if not preadAll(t.fd, r.buf, at): raise newException(IOError, "cannot read keys of " & t.path)
  r.base = at

proc keyOf(t: TableFile, r: var KeyReader, e: IdxEntry): string =
  ## The key of an entry, checked against the entry's hash.
  let at = t.keysOff + int64(e.keyOff)
  if at < r.base or at + 2 > r.base + r.buf.len: t.fillAt(r, at, 2)
  let n = int(getU(r.buf, int(at - r.base), 2))
  if at + 2 + n > r.base + r.buf.len: t.fillAt(r, at, 2 + n)
  let p = int(at - r.base) + 2
  result = newString(n)
  for i in 0 ..< n: result[i] = char(r.buf[p + i])
  if keyHash(result) != e.hash: raise corrupt(t.path, "key does not match its hash")

proc readOwners*(t: TableFile, ot: var OwnerTable) =
  ## Adds the file's owner table to `ot` (a pod already there keeps its owner).
  if t.ownersLen == 0: return
  var buf = newSeq[byte](t.ownersLen)
  if not preadAll(t.fd, buf, t.ownersOff):
    raise newException(IOError, "cannot read owners of " & t.path)
  if crc32c(buf) != t.ownersCrc: raise corrupt(t.path, "bad owner checksum")
  try:
    decodeOwners(buf, ot)
  except ValueError:
    raise corrupt(t.path, "bad owner table")

proc readKeys*(t: TableFile): seq[string] =
  ## Every key of the file, in index order.
  var buf = newSeq[byte](t.keysLen)
  if t.keysLen > 0 and not preadAll(t.fd, buf, t.keysOff):
    raise newException(IOError, "cannot read keys of " & t.path)
  if crc32c(buf) != t.keysCrc: raise corrupt(t.path, "bad key checksum")
  var p = 0
  while p < buf.len:
    if p + 2 > buf.len: raise corrupt(t.path, "short key")
    let n = int(getU(buf, p, 2))
    if p + 2 + n > buf.len: raise corrupt(t.path, "short key")
    result.add bytesToString(buf.toOpenArray(p + 2, p + 1 + n))
    p += 2 + n
  if result.len != t.count: raise corrupt(t.path, "key count")

type Cursor = object        ## reads the index of a file in order, with keys
  t: TableFile
  buf: array[64 * IdxLen, byte]
  have, at, next: int
  cur: IdxEntry
  key: string
  keys: KeyReader
  done: bool

proc advance(c: var Cursor) =
  if c.at >= c.have:
    let left = c.t.count - c.next
    if left <= 0:
      c.done = true
      return
    let n = min(left, 64)
    if not preadAll(c.t.fd, c.buf.toOpenArray(0, n * IdxLen - 1),
                    c.t.indexOff + int64(c.next) * IdxLen):
      raise newException(IOError, "cannot read the index of " & c.t.path)
    c.have = n
    c.at = 0
    c.next += n
  let prev = c.cur.hash
  let first = c.next - c.have + c.at == 0
  c.cur = parseIdx(c.buf, c.at * IdxLen)
  inc c.at
  if not first and c.cur.hash <= prev: raise corrupt(c.t.path, "index not sorted")
  c.key = c.t.keyOf(c.keys, c.cur)

proc cursor(t: TableFile): Cursor =
  result = Cursor(t: t)
  result.advance()

type Blocks* = seq[tuple[present: seq[bool], vals: seq[float64]]]

proc packEntry(blocks: seq[seq[byte]]): seq[byte] =
  result.add byte(blocks.len)
  for b in blocks:
    result.putU(uint64(b.len), 4)
    result.add b

proc seriesEntry*(present: openArray[bool], vals: openArray[float64]): seq[byte] =
  ## One level-0 series as an entry of a sealed file (decodeEntry reads it).
  zstdCompress(packEntry(@[encodeBlock(present, vals)]))

proc decodeEntry*(t: TableFile, payload: seq[byte], blocks: var Blocks) =
  let raw = if t.sealed: zstdDecompress(payload, 8 * maxInnerBytes()) else: payload
  if raw.len < 1: raise newException(ValueError, "empty entry in " & t.path)
  let n = int(raw[0])
  blocks.setLen n
  var p = 1
  for i in 0 ..< n:
    if p + 4 > raw.len: raise newException(ValueError, "short entry in " & t.path)
    let l = int(getU(raw, p, 4))
    p += 4
    if p + l > raw.len: raise newException(ValueError, "short block in " & t.path)
    decodeBlock(raw.toOpenArray(p, p + l - 1), blocks[i].present, blocks[i].vals)
    p += l

type Verdict* = enum
  vOk, vCorrupt, vUnreadable, vMissing

proc verifyTable*(path: string, why: var string, bytes: var int64): Verdict =
  ## Checks every part of a file: structure, header, index order, every
  ## entry, key and owner record. `bytes` grows by the file's size.
  var t: TableFile
  try:
    t = openTable(path)
  except MissingFile:
    return vMissing
  except CorruptFile as e:
    why = e.msg
    return vCorrupt
  except IOError as e:
    why = e.msg
    return vUnreadable
  defer:
    dropCache(t.fd)
    t.close()
  bytes += t.size
  try:
    var idx = newSeq[byte](t.count * IdxLen)
    if idx.len > 0 and not preadAll(t.fd, idx, t.indexOff):
      raise newException(IOError, "cannot read the index of " & path)
    if crc32c(idx) != t.indexCrc: raise corrupt(path, "bad index checksum")
    # the keys are read as bytes and hashed in place: a list of strings of
    # every key would cost as much memory as the keys again
    var kbuf = newSeq[byte](t.keysLen)
    if t.keysLen > 0 and not preadAll(t.fd, kbuf, t.keysOff):
      raise newException(IOError, "cannot read keys of " & path)
    if crc32c(kbuf) != t.keysCrc: raise corrupt(path, "bad key checksum")
    var kp = 0
    var payload: seq[byte]
    for i in 0 ..< t.count:
      let e = parseIdx(idx, i * IdxLen)
      if i > 0 and e.hash <= parseIdx(idx, (i - 1) * IdxLen).hash:
        raise corrupt(path, "index not sorted")
      if kp + 2 > kbuf.len: raise corrupt(path, "short key")
      let n = int(getU(kbuf, kp, 2))
      if kp + 2 + n > kbuf.len: raise corrupt(path, "short key")
      if keyHashBytes(kbuf.toOpenArray(kp + 2, kp + 1 + n)) != e.hash: raise corrupt(path, "key does not match its hash")
      kp += 2 + n
      t.readPayload(e, payload)
    if kp != kbuf.len: raise corrupt(path, "key count")
    var ot: OwnerTable
    t.readOwners(ot)
    vOk
  except CorruptFile as e:
    why = e.msg
    vCorrupt
  except IOError as e:
    why = e.msg
    vUnreadable

# ---------------------------------------------------------------- writing files

type TableWriter = object
  ## Entries go to the file as they come. The index and the keys follow the
  ## entries, but they are written first to two side files (`<tmp>.i` and
  ## `<tmp>.k`) and copied in at the end, so the memory of a writer does not
  ## grow with the number of series.
  w, iw, kw: FileWriter
  owners: seq[byte]
  indexCrc, keysCrc: uint32
  keysLen: int
  count: int
  tmp, final, magic: string
  first: int64
  step, slots: int
  digest: uint64
  last: uint64

proc closeSide(w: var FileWriter): bool =
  ## Writes what is buffered and closes (the side files are not synced: they are
  ## copied into the table, and that is synced).
  if w.fd < 0: return false
  if w.buf.len > 0 and not writeAllFd(w.fd, w.buf): w.ok = false
  w.buf.setLen 0
  discard posix.close(w.fd)
  w.fd = -1
  w.ok

proc abort(t: var TableWriter) =
  ## Closes and removes the file and its side files.
  for w in [addr t.w, addr t.iw, addr t.kw]:
    if w[].fd >= 0:
      discard posix.close(w[].fd)
      w[].fd = -1
  removeFile(t.tmp)
  removeFile(t.tmp & ".i")
  removeFile(t.tmp & ".k")

proc beginTable(final, magic: string, first: int64, step, slots: int): TableWriter =
  result = TableWriter(final: final, tmp: final & ".tmp", magic: magic, first: first,
                       step: step, slots: slots)
  result.w = openWriter(result.tmp)
  result.iw = openWriter(result.tmp & ".i")
  result.kw = openWriter(result.tmp & ".k")
  if result.w.ok: result.w.add header(magic, first, step, slots, 0)

proc addEntry(t: var TableWriter, kh: uint64, key: string, payload: openArray[byte]) =
  ## Entries go in ascending key-hash order, each hash once.
  doAssert t.count == 0 or kh > t.last, "entries out of order"
  doAssert key.len <= 0xffff
  t.last = kh
  var ie: seq[byte]
  ie.putU(kh, 8)
  ie.putU(uint64(t.w.pos), 4)
  ie.putU(uint64(payload.len), 4)
  ie.putU(uint64(crc32c(payload)), 4)
  ie.putU(uint64(t.keysLen), 4)
  var ke: seq[byte]
  ke.putU(uint64(key.len), 2)
  for c in key: ke.add byte(c)
  t.indexCrc = crc32c(ie, t.indexCrc)
  t.keysCrc = crc32c(ke, t.keysCrc)
  t.iw.add ie
  t.kw.add ke
  t.keysLen += ke.len
  t.w.add payload
  inc t.count

proc setOwners(t: var TableWriter, ot: OwnerTable) =
  if ot.len == 0: return
  t.owners = encodeOwners(ot)
  t.digest += ownersDigest(ot)

proc copyIn(t: var TableWriter, path: string) =
  ## Appends a side file to the table, in pieces.
  let fd = posix.open(path.cstring, O_RDONLY)
  if fd < 0:
    t.w.ok = false
    return
  var st: Stat
  if fstat(fd, st) != 0: t.w.ok = false
  var buf = newSeq[byte](16384)
  var off = 0'i64
  let size = if t.w.ok: int64(st.st_size) else: 0'i64
  while off < size:
    let n = int(min(int64(buf.len), size - off))
    if not preadAll(fd, buf.toOpenArray(0, n - 1), off):
      t.w.ok = false
      break
    t.w.add buf.toOpenArray(0, n - 1)
    off += n
  discard posix.close(fd)

proc endTable(t: var TableWriter, tag: string, written: var int64): bool =
  if not t.iw.closeSide(): t.w.ok = false
  if not t.kw.closeSide(): t.w.ok = false
  if not t.w.ok:
    t.abort()
    return false
  if t.digest == 0: t.digest = 1            # 0 means "nothing there"
  let indexOff = t.w.pos
  t.copyIn(t.tmp & ".i")
  let keysOff = t.w.pos
  t.copyIn(t.tmp & ".k")
  let ownersOff = t.w.pos
  t.w.add t.owners
  removeFile(t.tmp & ".i")
  removeFile(t.tmp & ".k")
  var ftr: seq[byte]
  ftr.putU(uint64(indexOff), 8)
  ftr.putU(uint64(t.count), 4)
  ftr.putU(uint64(keysOff), 8)
  ftr.putU(uint64(t.keysLen), 4)
  ftr.putU(uint64(ownersOff), 8)
  ftr.putU(uint64(t.owners.len), 4)
  ftr.putU(uint64(t.indexCrc), 4)
  ftr.putU(uint64(t.keysCrc), 4)
  ftr.putU(uint64(crc32c(t.owners)), 4)
  let hdr = header(t.magic, t.first, t.step, t.slots, t.digest)
  ftr.putU(uint64(crc32c(ftr, crc32c(hdr))), 4)
  for c in tag: ftr.add byte(c)
  t.w.add ftr
  if t.w.ok:
    if not writeAllFd(t.w.fd, t.w.buf): t.w.ok = false
    t.w.buf.setLen 0
    if pwrite(t.w.fd, hdr[24].unsafeAddr, 8, Off(24)) != 8: t.w.ok = false
  if not t.w.finish():
    removeFile(t.tmp)
    return false
  written += t.w.pos
  try:
    moveFile(t.tmp, t.final)           # rename(2) within one file system
  except OSError:
    return false
  if not syncDir(t.final.parentDir):
    return false      # the rename may not last: the inputs stay, the span is sealed again later
  true

# ---------------------------------------------------------------- names

proc levelDir*(dir: string, level: int): string = dir / ("l" & $level)

proc spanStart*(spanSlots: int, slot: int64): int64 =
  slot - floorMod(slot, int64(spanSlots))

proc stamp(): string =
  let t = getTime()
  align($(t.toUnix * 1_000_000_000 + t.nanosecond), 20, '0')

proc parseName(name: string): (char, int64) =
  ## ('w', first slot) or ('s', first slot); ('?', 0) otherwise.
  if name.len > 3 and name[1] == '-' and name[0] in {'w', 's'}:
    let parts = name[2 .. ^1].split({'-', '.'})
    try:
      return (name[0], parseBiggestInt(parts[0]))
    except ValueError:
      return ('?', 0'i64)
  ('?', 0'i64)

iterator tableFiles*(dir: string): (char, int64, string) =
  ## Window and segment files of one level directory, oldest first; files of
  ## the same window by their time stamp (the later one wins when merged).
  var found: seq[(char, int64, string)]
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    let name = path.extractFilename
    if not (name.endsWith(".rw") or name.endsWith(".rs")): continue
    let (k, first) = parseName(name)
    if k != '?': found.add (k, first, path)
  found.sort(proc (a, b: (char, int64, string)): int =
    result = cmp(a[1], b[1])
    if result == 0: result = cmp(a[2], b[2]))
  for f in found: yield f

# ---------------------------------------------------------------- store

proc podOfKey(key: string): string =
  ## "namespace \x1f pod" of a pod or container series, "" otherwise.
  let f = key.split('\x1f')
  if f.len == 5 and f[3].len > 0: podKey(f[2], f[3]) else: ""

proc newStore*(dir: string, windowSlots: int, levels: seq[LevelSpec]): Store =
  ## Raises IOError on a data directory of format 1 (it has keys.log).
  doAssert levels.len >= 1
  doAssert windowSlots in 1 .. 64 and levels[0].spanSlots mod windowSlots == 0,
    "window slots must divide the level-0 span and be at most 64"
  for i, l in levels:
    doAssert l.spanSlots in 1 .. MaxSlots and l.step > 0
    if i > 0:
      let lo = levels[i - 1]
      doAssert l.step mod lo.step == 0, "a level step is a multiple of the one below"
      doAssert (lo.spanSlots * lo.step) mod l.step == 0,
        "a span of the level below fills whole slots of the next level"
      doAssert (l.spanSlots * l.step) mod (lo.spanSlots * lo.step) == 0,
        "a span holds whole spans of the level below"
  if fileExists(dir / "keys.log"):
    raise newException(IOError, dir & " holds data of format 1 (keys.log), " &
      "which this version does not read: move it away and start empty; " &
      "replica repair fills it from a peer")
  createDir(dir)
  for i in 0 ..< levels.len:
    createDir(levelDir(dir, i))
    # what a crash left of a file in the making (the program is the only writer here)
    for kind, path in walkDir(levelDir(dir, i)):
      if kind == pcFile and (path.endsWith(".tmp") or path.endsWith(".tmp.i") or
                             path.endsWith(".tmp.k")):
        removeFile(path)
  Store(dir: dir, windowSlots: windowSlots, levels: levels)

proc step*(s: Store): int = s.levels[0].step

proc seriesCount*(s: Store): int = s.keys.len
  ## Series in the head window.

proc idFor(s: var Store, key: string): int32 =
  ## The index of a key in the head; -1 when it cannot be kept (too long,
  ## or another key of the head has the same hash).
  result = s.ids.getOrDefault(key, -1)
  if result >= 0: return
  if key.len == 0 or key.len > 0xffff: return -1
  let kh = keyHash(key)
  if kh in s.byHash: return -1
  result = int32(s.keys.len)
  s.ids[key] = result
  s.byHash[kh] = result
  s.keys.add key
  s.hashes.add kh
  s.headVals.setLen (int(result) + 1) * s.windowSlots
  s.headMask.setLen int(result) + 1

proc setOwners*(s: var Store, listed: openArray[(string, string, Owner)]) =
  ## The owners from a listing of pods (namespace, pod, owner). Owners of
  ## pods that are not listed any more are kept while the head window holds
  ## their series, then dropped: a window file keeps what it needs.
  var t: OwnerTable
  for k in s.keys:
    let pk = podOfKey(k)
    if pk.len > 0 and pk in s.owners: t[pk] = s.owners[pk]
  for (ns, pod, o) in listed: t[podKey(ns, pod)] = o
  s.owners = t

proc knowsOwner*(s: Store, ns, pod: string): bool = podKey(ns, pod) in s.owners

proc slotOf*(s: Store, tsMs: int64): int64 = tsMs div 1000 div s.step

proc add*(s: var Store, key: string, slot: int64, value: float64) =
  ## Puts a sample into the head window. A slot outside the window is late
  ## (or early) and dropped, counted; the caller flushes before passing it.
  if s.window == 0:
    s.window = slot - floorMod(slot, int64(s.windowSlots))
  let off = slot - s.window
  if off < 0 or off >= s.windowSlots:
    inc s.late
    return
  let id = s.idFor(key)
  if id < 0:
    inc s.dropped
    return
  s.headVals[int(id) * s.windowSlots + int(off)] = value
  s.headMask[id] = s.headMask[id] or (1'u64 shl off)
  inc s.added

proc quarantine*(s: var Store, path: string) =
  ## Moves a corrupt file aside as `<path>.bad`: its range is then empty, and
  ## replica repair fills it from a peer. The .bad file is kept for a look
  ## and deleted with the data of its time.
  try:
    moveFile(path, path & ".bad")
  except OSError:
    inc s.writeErrors
    return
  if not syncDir(path.parentDir): inc s.writeErrors
  inc s.corruptFiles
  s.quarantined.add path

proc writeWindow(s: var Store): bool =
  ## The head window as one level-0 window file.
  if s.keys.len == 0: return true
  let final = levelDir(s.dir, 0) / ("w-" & $s.window & "-" & stamp() & ".rw")
  var tw = beginTable(final, WinMagic, s.window, s.step, s.windowSlots)
  var order = newSeq[(uint64, int)](s.keys.len)
  for i in 0 ..< order.len: order[i] = (s.hashes[i], i)
  order.sort()
  var present = newSeq[bool](s.windowSlots)
  var vals: seq[float64]
  var ot: OwnerTable
  for (_, id) in order:
    let m = s.headMask[id]
    if m == 0: continue
    vals.setLen 0
    for j in 0 ..< s.windowSlots:
      present[j] = ((m shr j) and 1) == 1
      if present[j]: vals.add s.headVals[id * s.windowSlots + j]
    tw.addEntry(s.hashes[id], s.keys[id], packEntry(@[encodeBlock(present, vals)]))
    tw.digest += seriesDigest(s.hashes[id], presenceBits(present))
    let pk = podOfKey(s.keys[id])
    if pk.len > 0 and pk in s.owners: ot[pk] = s.owners[pk]
  tw.setOwners(ot)
  tw.endTable("RSWE", s.bytesWritten)

proc minHash(cursors: openArray[Cursor], h: var uint64): bool =
  for c in cursors:
    if not c.done and (not result or c.cur.hash < h):
      h = c.cur.hash
      result = true

proc sealSpan(s: var Store, li: int, span: int64, windows: seq[string]): bool =
  ## Merges the window files of one span of level `li` into a segment, writes
  ## the aggregates of the span into the next level, deletes the windows.
  ## Every input is checked whole first: a corrupt one is moved aside, and
  ## one that cannot be read stops the seal (it is tried again later).
  let lv = s.levels[li]
  let n = lv.spanSlots
  # A window of a span that is already sealed (a repair patch) is merged
  # with the segment; the segment goes first, so the windows win per slot.
  var inputs = @[levelDir(s.dir, li) / ("s-" & $span & ".rs")] & windows
  var good: seq[string]
  for i, p in inputs:
    var why = ""
    case verifyTable(p, why, s.bytesVerified)
    of vOk: good.add p
    of vMissing: discard
    of vCorrupt: s.quarantine(p)
    of vUnreadable:
      inc s.writeErrors          # never replace what we cannot read
      return false
  var cursors: seq[Cursor]
  defer:
    for c in cursors.mitems: c.t.close()
  try:
    for p in good: cursors.add cursor(openTable(p))
  except IOError:
    inc s.writeErrors
    return false
  var seg = beginTable(levelDir(s.dir, li) / ("s-" & $span & ".rs"), SegMagic,
                       span, lv.step, n)
  let next = li + 1 < s.levels.len
  var nxt: TableWriter
  var ratio, outSlots: int
  if next:
    let nl = s.levels[li + 1]
    ratio = nl.step div lv.step
    outSlots = n div ratio
    nxt = beginTable(levelDir(s.dir, li + 1) / ("w-" & $(span div ratio) & "-" &
                     stamp() & ".rw"), WinMagic, span div ratio, nl.step, outSlots)
  var ot: OwnerTable
  var vals: seq[seq[float64]]            # per block: values ...
  var has: seq[seq[bool]]                # ... and presence, over the span
  var payload: seq[byte]
  var blocks: Blocks
  try:
    for c in cursors: c.t.readOwners(ot)
    var h: uint64
    while cursors.minHash(h):
      var nb = 0
      var key = ""
      for c in cursors.mitems:
        if c.done or c.cur.hash != h: continue
        if key.len == 0: key = c.key
        if c.key != key:                   # two keys, one hash: the first stays
          inc s.dropped
          c.advance()
          continue
        c.t.readPayload(c.cur, payload)
        decodeEntry(c.t, payload, blocks)
        if nb == 0:
          nb = blocks.len
          has.setLen nb
          vals.setLen nb
          for b in 0 ..< nb:
            has[b] = newSeq[bool](n)
            vals[b] = newSeq[float64](n)
        let base = int(c.t.first - span)
        for b in 0 ..< min(nb, blocks.len):
          var k = 0
          for j, p in blocks[b].present:
            if p:
              let slot = base + j
              if slot >= 0 and slot < n:
                has[b][slot] = true        # a later window file wins
                vals[b][slot] = blocks[b].vals[k]
              inc k
        c.advance()
      if nb == 0: continue
      var outBlocks: seq[seq[byte]]
      var any = false
      for b in 0 ..< nb:
        var vs: seq[float64]
        for i in 0 ..< n:
          if has[b][i]: vs.add vals[b][i]
        if vs.len > 0: any = true
        outBlocks.add encodeBlock(has[b], vs)
      if not any: continue
      seg.addEntry(h, key, zstdCompress(packEntry(outBlocks)))
      seg.digest += seriesDigest(h, presenceBits(has[0]))
      if next:
        # last, min, max, avg (and count) over `ratio` slots; from raw values (one block) or from the same
        # aggregate of the level below (four blocks, or five with the count of occupied slots). The count of
        # a window is the number of raw slots that held a value; the avg of a window is the mean of those
        # slots, so a coarser avg weights its children by their counts. A child with no count (a file from
        # before the count) makes the count of the window unknown (absent) and its avg a plain mean.
        let outN = if nb == 1 or nb >= 5: 5 else: 4
        var aggBlocks: seq[seq[byte]]
        var anyOut = false
        for a in 0 ..< outN:
          let b = if nb == 1: 0 elif a == CountAgg: 3 else: a   # the count goes by the slots of the avg
          var pres = newSeq[bool](outSlots)
          var outV: seq[float64]
          for o in 0 ..< outSlots:
            var cnt = 0                    # children with a value in this aggregate
            var last, mn, mx, sum: float64
            var wsum, wcnt: float64        # weighted avg: sum of avg * count, sum of counts
            var known = true               # every child has its count
            for k in 0 ..< ratio:
              let i = o * ratio + k
              if has[b][i]:
                let v = vals[b][i]
                if cnt == 0:
                  mn = v
                  mx = v
                else:
                  mn = min(mn, v)
                  mx = max(mx, v)
                last = v
                sum += v
                inc cnt
                if nb == 1:
                  wsum += v
                  wcnt += 1
                elif nb >= 5 and has[4][i]:
                  wsum += v * vals[4][i]
                  wcnt += vals[4][i]
                else:
                  known = false
            if cnt > 0:
              case a
              of 0: outV.add last
              of 1: outV.add mn
              of 2: outV.add mx
              of 3: outV.add(if known and wcnt > 0: wsum / wcnt else: sum / float64(cnt))
              else:
                # the count: the raw slots under this window, or the sum of the counts of the children
                if nb == 1: outV.add float64(cnt)
                elif known: outV.add wcnt
                else: continue
              pres[o] = true
          if outV.len > 0: anyOut = true
          aggBlocks.add encodeBlock(pres, outV)
        if anyOut: nxt.addEntry(h, key, packEntry(aggBlocks))
  except IOError, ValueError:
    # checked a moment ago, so a read that fails now is not a fault of the file
    inc s.writeErrors
    seg.abort()
    if next: nxt.abort()
    return false
  seg.setOwners(ot)
  if next: nxt.setOwners(ot)
  if not seg.endTable("RSSE", s.bytesWritten): return false
  if next and not nxt.endTable("RSWE", s.bytesWritten): return false
  for p in good:
    if p.endsWith(".rw"): removeFile(p)
  inc s.sealedSpans
  true

proc maintain*(s: var Store, nowSeconds: int64) =
  ## For every level, from the lowest: seals each finished span that still has
  ## window files, and deletes segments (and files moved aside) older than
  ## the retention.
  for li, lv in s.levels:
    let current = spanStart(lv.spanSlots, nowSeconds div lv.step)
    let keepFrom = current - int64(lv.retentionSpans) * lv.spanSlots
    var bySpan: OrderedTable[int64, seq[string]]
    for (k, first, path) in tableFiles(levelDir(s.dir, li)):
      let sp = spanStart(lv.spanSlots, first)
      if k == 'w' and sp < current:
        if li == 0 and sp in s.hold: continue   # seal once, after the last patch
        bySpan.mgetOrPut(sp, @[]).add path
      elif k == 's' and lv.retentionSpans > 0 and first < keepFrom:
        removeFile(path)
        inc s.deletedSegments
    if lv.retentionSpans > 0:
      for kind, path in walkDir(levelDir(s.dir, li)):
        if kind == pcFile and path.endsWith(".bad"):
          let (k, first) = parseName(path.extractFilename)
          if k != '?' and spanStart(lv.spanSlots, first) < keepFrom: removeFile(path)
    for span, files in bySpan:
      if not s.sealSpan(li, span, files): inc s.writeErrors

proc scrub*(s: var Store, budget = ScrubBudget) =
  ## Checks whole files, the next ones after those checked last time, until
  ## `budget` bytes were read; a corrupt one is moved aside. Every file is
  ## checked again after all the others were.
  var all: seq[string]
  for li in 0 ..< s.levels.len:
    for (k, first, path) in tableFiles(levelDir(s.dir, li)): all.add path
  if all.len == 0: return
  all.sort()
  var i = all.upperBound(s.scrubAt)
  var read = 0'i64
  for _ in 0 ..< all.len:
    if read >= budget: break
    if i >= all.len: i = 0
    let p = all[i]
    var why = ""
    case verifyTable(p, why, read)
    of vOk: inc s.verifiedFiles
    of vCorrupt: s.quarantine(p)
    of vUnreadable: inc s.writeErrors
    of vMissing: discard
    s.scrubAt = p
    inc i
  s.bytesVerified += read

proc flush*(s: var Store) =
  ## Writes the head window, starts the next one, seals finished spans and
  ## checks some files.
  if s.window == 0: return
  s.meter.measure(phWindow):
    if not s.writeWindow(): inc s.writeErrors
  s.ids.clear()
  s.byHash.clear()
  s.keys.setLen 0
  s.hashes.setLen 0
  s.headVals.setLen 0
  s.headMask.setLen 0
  s.window += s.windowSlots
  inc s.flushes
  s.meter.measure(phSeal):
    s.maintain(s.window * s.step)
  s.meter.measure(phScrub):
    s.scrub()

proc advanceTo*(s: var Store, slot: int64) =
  ## Flushes the head window when `slot` is past it and moves the head to the
  ## window of `slot`. Windows in between have no data: they are skipped, not
  ## flushed one by one (a pause of an hour is 60 of them with 1-minute
  ## windows, and each flush also seals and checks files).
  if s.window == 0 or slot < s.window + s.windowSlots: return
  s.flush()
  if slot >= s.window + s.windowSlots:
    s.window = slot - floorMod(slot, int64(s.windowSlots))
    s.maintain(s.window * s.step)

proc writePatch*(s: var Store, level: int, first: int64, slots: int,
                 entries: var seq[(string, seq[bool], seq[float64])],
                 owners: OwnerTable = initTable[string, Owner]()): bool =
  ## A window file of level `level` that starts at `first`: the repair path
  ## puts the slots it filled and the owners it lacked there (key, presence,
  ## values). It is merged with the rest of its span when the span is
  ## sealed (again). Of keys with the same hash the first one stays.
  if entries.len == 0 and owners.len == 0: return true
  entries.sort(proc (a, b: (string, seq[bool], seq[float64])): int =
    cmp(keyHash(a[0]), keyHash(b[0])))
  let final = levelDir(s.dir, level) / ("w-" & $first & "-" & stamp() & ".rw")
  var tw = beginTable(final, WinMagic, first, s.levels[level].step, slots)
  var last = 0'u64
  for i, (key, present, vals) in entries:
    let kh = keyHash(key)
    if (i > 0 and kh == last) or key.len > 0xffff:
      inc s.dropped
      continue
    last = kh
    tw.addEntry(kh, key, packEntry(@[encodeBlock(present, vals)]))
    tw.digest += seriesDigest(kh, presenceBits(present))
  tw.setOwners(owners)
  tw.endTable("RSWE", s.bytesWritten)

proc close*(s: var Store) =
  ## Nothing is open between calls; kept for callers that end a store.
  discard

# ---------------------------------------------------------------- reading

iterator entries*(t: TableFile): IdxEntry =
  var c = cursor(t)
  while not c.done:
    yield c.cur
    c.advance()

proc readEntry*(t: TableFile, e: IdxEntry, buf: var seq[byte]) = readPayload(t, e, buf)

proc findEntry*(t: TableFile, kh: uint64, e: var IdxEntry): bool =
  ## Binary search of the index (sorted by key hash).
  var lo = 0
  var hi = t.count - 1
  var buf: array[IdxLen, byte]
  while lo <= hi:
    let mid = (lo + hi) div 2
    if not preadAll(t.fd, buf, t.indexOff + int64(mid) * IdxLen):
      raise newException(IOError, "cannot read the index of " & t.path)
    let got = getU(buf, 0, 8)
    if got == kh:
      e = parseIdx(buf, 0)
      return true
    if got < kh: lo = mid + 1 else: hi = mid - 1
  false

proc overlaps(t: TableFile, fromS, toS: int64): bool =
  (t.first + t.slots) * t.step > fromS and t.first * t.step <= toS

proc history*(dir, key: string, level = 0, agg = 0,
              fromS = low(int64), toS = high(int64)): seq[(int64, float64)] =
  ## (unix seconds, value) of one series on one level within [fromS, toS],
  ## oldest first; when files overlap, the later file wins. On a level above
  ## 0, `agg` picks last, min, max or avg (see AggNames). A file that cannot
  ## be read or fails a check is left out.
  let kh = keyHash(key)
  var payload: seq[byte]
  var blocks: Blocks
  var e: IdxEntry
  var kr: KeyReader
  for (kind, first, path) in tableFiles(levelDir(dir, level)):
    var t: TableFile
    try:
      t = openTable(path)
    except IOError:
      continue
    defer: t.close()
    if not t.overlaps(fromS, toS): continue
    try:
      if not t.findEntry(kh, e): continue
      kr.buf.setLen 0
      if t.keyOf(kr, e) != key: continue           # another key, same hash
      readPayload(t, e, payload)
      decodeEntry(t, payload, blocks)
    except IOError, ValueError:
      continue
    if blocks.len == 1 and agg == CountAgg: continue    # level 0 has no count: an empty answer
    let b = if blocks.len == 1: 0 else: agg
    if b >= blocks.len: continue                        # no count block in an old file: an empty answer
    var k = 0
    for j, pr in blocks[b].present:
      if pr:
        let sec = (t.first + j) * t.step
        if sec >= fromS and sec <= toS: result.add (sec, blocks[b].vals[k])
        inc k
  # stable sort by time, then keep the last value of each time (later file)
  result.sort(proc (a, b: (int64, float64)): int = cmp(a[0], b[0]))
  var w = 0
  for i in 0 ..< result.len:
    if w > 0 and result[w - 1][0] == result[i][0]:
      result[w - 1] = result[i]
    else:
      result[w] = result[i]
      inc w
  result.setLen w

proc seriesKeys*(dir: string, level = 0, fromS = low(int64),
                 toS = high(int64)): seq[string] =
  ## The keys of the series in the files of a level that hold any time of
  ## [fromS, toS], sorted. A file that cannot be read is left out.
  var found: HashSet[string]
  for (kind, first, path) in tableFiles(levelDir(dir, level)):
    var t: TableFile
    try:
      t = openTable(path)
    except IOError:
      continue
    defer: t.close()
    if not t.overlaps(fromS, toS): continue
    try:
      for k in t.readKeys(): found.incl k
    except IOError:
      continue
  for k in found: result.add k
  result.sort()

# ---------------------------------------------------------------- ranges

type
  SeriesProc* = proc (kh: uint64, key: string, present: seq[bool],
                      vals: seq[float64]) {.closure, gcsafe.}

proc rangeFiles(dir: string, level: int, first: int64, slots: int): seq[TableFile] =
  ## Open files of a level that hold slots of [first, first + slots), in the
  ## order of tableFiles (a later one wins). Raises on a file that cannot be
  ## opened or fails its header check.
  try:
    for (kind, f, path) in tableFiles(levelDir(dir, level)):
      var t: TableFile
      try:
        t = openTable(path)
      except MissingFile:
        continue                   # moved aside or sealed meanwhile
      if t.first < first + slots and t.first + t.slots > first: result.add t
      else: t.close()
  except IOError:
    for t in result.mitems: t.close()
    raise

proc mergeRange*(dir: string, level: int, first: int64, slots: int,
                 onSeries: SeriesProc, owners: var OwnerTable,
                 only: HashSet[uint64] = initHashSet[uint64](), filtered = false) =
  ## Every series with a slot in [first, first + slots) of a level, merged
  ## over the files that hold the range (a later file wins per slot), one
  ## series at a time in key-hash order, with `present` cut to the range;
  ## and the union of their owner tables. Level 0 only (one block per
  ## entry). With `filtered`, only the series of `only` are read and
  ## decoded; the others are skipped by their index entry (a fetch of 100
  ## series of 5 000 must not decompress all of them). Raises CorruptFile
  ## (with the file) on a file that fails a check.
  doAssert level == 0
  var cursors: seq[Cursor]
  let files = rangeFiles(dir, level, first, slots)
  defer:
    for t in files:
      var x = t
      x.close()
  for t in files:
    t.readOwners(owners)
    cursors.add cursor(t)
  var payload: seq[byte]
  var blocks: Blocks
  var has = newSeq[bool](slots)
  var vals = newSeq[float64](slots)
  var h: uint64
  while cursors.minHash(h):
    if filtered and h notin only:
      for c in cursors.mitems:
        if not c.done and c.cur.hash == h: c.advance()
      continue
    for i in 0 ..< slots: has[i] = false
    var any = false
    var key = ""
    for c in cursors.mitems:
      if c.done or c.cur.hash != h: continue
      if key.len == 0: key = c.key
      if c.key != key:                     # two keys, one hash: the first stays
        c.advance()
        continue
      readPayload(c.t, c.cur, payload)
      try:
        decodeEntry(c.t, payload, blocks)
      except ValueError as e:
        raise corrupt(c.t.path, e.msg)
      let off = int(c.t.first - first)
      var k = 0
      for j, p in blocks[0].present:
        if p:
          let i = off + j
          if i >= 0 and i < slots:
            has[i] = true
            vals[i] = blocks[0].vals[k]
            any = true
          inc k
      c.advance()
    if not any: continue
    var vs: seq[float64]
    for i in 0 ..< slots:
      if has[i]: vs.add vals[i]
    onSeries(h, key, has, vs)

proc rangeDigest*(dir: string, level: int, first: int64, slots: int): uint64 =
  ## Presence digest of [first, first + slots): the one recorded in the file
  ## when a single file is exactly that range, computed otherwise. 0 when the
  ## range holds nothing.
  let files = rangeFiles(dir, level, first, slots)
  var fast = 0'u64
  if files.len == 1 and files[0].first == first and files[0].slots == slots:
    fast = files[0].digest
  for t in files:
    var x = t
    x.close()
  if fast != 0 or files.len == 0: return fast
  var d = 0'u64
  var owners: OwnerTable
  mergeRange(dir, level, first, slots, proc (kh: uint64, key: string,
             present: seq[bool], vals: seq[float64]) {.gcsafe.} =
    d += seriesDigest(kh, presenceBits(present)), owners)
  d += ownersDigest(owners)
  if d == 0: d = 1
  d

proc units*(dir: string, level: int): seq[(int64, int)] =
  ## (first slot, slots) of every file of a level, each once, oldest first:
  ## a sealed span, a window of the open span, or a patch of either.
  var seen: seq[(int64, int)]
  for (kind, f, path) in tableFiles(levelDir(dir, level)):
    try:
      var t = openTable(path)
      let u = (t.first, t.slots)
      t.close()
      if u notin seen: seen.add u
    except IOError:
      # a damaged file is not offered
      stderr.writeLine "store: ", path, " is damaged, not offered: ", getCurrentExceptionMsg()
  seen

proc ownersIn*(dir: string, level: int, fromS, toS: int64): OwnerTable =
  ## The union of the owner tables of the files of a level that hold any
  ## time of [fromS, toS]. A file that cannot be read is left out.
  for (kind, f, path) in tableFiles(levelDir(dir, level)):
    var t: TableFile
    try:
      t = openTable(path)
    except IOError:
      continue
    defer: t.close()
    if not t.overlaps(fromS, toS): continue
    try:
      t.readOwners(result)
    except IOError:
      stderr.writeLine "store: owners of ", path, " cannot be read: ", getCurrentExceptionMsg()
