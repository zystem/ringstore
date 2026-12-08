## Slot store, time-partitioned, with levels.
##
## Level 0 holds the scraped values at the base step (10 s by default); each
## further level holds four aggregates per slot (last, min, max, avg) at a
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
## Files:
##   keys.log                      u32 id, u16 length, key — append only
##   l<N>/w-<first>-<stamp>.rw     window file (entries not compressed)
##   l<N>/s-<first>.rs             sealed segment (entries zstd-compressed)
## Window and segment files: 32-byte header (magic, first slot, step, slots
## per block, u64 presence digest: segments only, 0 = not recorded), entries, index of count × (u32 id, u32 offset, u32 length)
## sorted by id, 16-byte footer (u64 index offset, u32 count, tag). An entry
## is u8 block count, then per block u32 length and an inner codec block
## (level 0: one block; other levels: last, min, max, avg). Little endian.
## The entry with id OwnersId (the last one) is the owner table of the pods
## the file holds series of (owners.nim); in a segment it is u32 length and
## the table compressed with zstd. The presence digest of a file covers its
## series and its owner table; window files have one too.

import std/[algorithm, hashes, math, os, posix, strutils, tables, times]
import codec, owners

const
  WinMagic = "RSWIN001"
  SegMagic = "RSSEG001"
  HdrLen = 32
  FtrLen = 16
  IdxLen = 12
  AggNames* = ["last", "min", "max", "avg"]
  OwnersId* = 0xFFFFFFFE'u32    ## entry id of the owner table

type
  LevelSpec* = object
    step*, spanSlots*, retentionSpans*: int   ## retention 0 = keep all
  Store* = object
    dir*: string
    windowSlots*: int
    levels*: seq[LevelSpec]
    window*: int64              ## first level-0 slot of the head window (0 = not started)
    ids: Table[Hash, int32]     ## hash of the key -> id; keys stay on disk
    hashes: seq[uint64]         ## id -> keyHash, the same on every replica
    pods: seq[string]           ## pod index -> "namespace \x1f pod"
    podIdx: Table[Hash, int32]
    seriesPod: seq[int32]       ## id -> pod index, -1 for a node series
    owners: Table[int32, Owner] ## pod index -> owner, as last listed
    headVals: seq[float64]      ## id * windowSlots + offset
    headMask: seq[uint64]
    keysFd: cint
    late*, added*, flushes*, sealedSpans*, writeErrors*, deletedSegments*: int
    bytesWritten*: int64

proc defaultLevels*(step = 10, rawSeconds = 7 * 86400,
                    coarseSeconds = 30 * 86400): seq[LevelSpec] =
  ## 10 s for a week and 30 s for a month, by default.
  let s0 = LevelSpec(step: step, spanSlots: 720)
  let s1 = LevelSpec(step: step * 3, spanSlots: 960)
  result = @[s0, s1]
  result[0].retentionSpans = (rawSeconds + s0.step * s0.spanSlots - 1) div (s0.step * s0.spanSlots)
  result[1].retentionSpans = (coarseSeconds + s1.step * s1.spanSlots - 1) div (s1.step * s1.spanSlots)

# ---------------------------------------------------------------- small I/O

proc putU(buf: var seq[byte], v: uint64, n: int) =
  for i in 0 ..< n: buf.add byte((v shr (8 * i)) and 0xff)

proc getU(buf: openArray[byte], off, n: int): uint64 =
  for i in 0 ..< n: result = result or (uint64(buf[off + i]) shl (8 * i))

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
  if fdatasync(w.fd) != 0: w.ok = false
  dropCache(w.fd)
  discard posix.close(w.fd)
  w.ok

proc syncDir(dir: string) =
  let fd = posix.open(dir.cstring, O_RDONLY)
  if fd >= 0:
    discard fsync(fd)
    discard posix.close(fd)

# ---------------------------------------------------------------- files

proc header(magic: string, first: int64, step, slots: int): seq[byte] =
  for c in magic: result.add byte(c)
  result.putU(cast[uint64](first), 8)
  result.putU(uint64(step), 4)
  result.putU(uint64(slots), 4)
  result.putU(0, 8)             # presence digest, set when the table ends

# ---------------------------------------------------------------- hashes

proc keyHash*(key: string): uint64 =
  ## FNV-1a 64 of the key: names a series across replicas (ids are local).
  result = 0xcbf29ce484222325'u64
  for c in key: result = (result xor uint64(ord(c))) * 0x100000001b3'u64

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
  ## The part of one series in a span digest. A span digest is the sum of
  ## these over its series, so it does not depend on the order of local ids.
  var h = kh
  for b in bits: h = mix64(h xor uint64(b))
  mix64(h xor uint64(bits.len))

proc ownersDigest*(t: OwnerTable): uint64 =
  ## The part of an owner table in a digest; does not depend on order.
  for k, o in t: result += mix64(keyHash(ownerRecord(k, o)) xor 0x6f776e657273'u64)

type
  IdxEntry* = object
    id*: uint32
    off*, len*: uint32
  TableFile* = object         ## an open window or segment file
    fd*: cint
    first*: int64
    digest*: uint64           ## presence digest of a segment (0 = not recorded)
    step*, slots*, count*: int
    indexOff: int64
    sealed*: bool
    path*: string

proc openTable*(path: string): TableFile =
  result.path = path
  result.fd = posix.open(path.cstring, O_RDONLY)
  if result.fd < 0: raise newException(IOError, "cannot open " & path)
  var st: Stat
  discard fstat(result.fd, st)
  let size = int64(st.st_size)
  var h: array[HdrLen, byte]
  var f: array[FtrLen, byte]
  if size < HdrLen + FtrLen or not preadAll(result.fd, h, 0) or
      not preadAll(result.fd, f, size - FtrLen):
    discard posix.close(result.fd)
    raise newException(IOError, "short file " & path)
  let magic = cast[string](h[0 ..< 8])
  if magic != WinMagic and magic != SegMagic:
    discard posix.close(result.fd)
    raise newException(IOError, "bad magic in " & path)
  result.sealed = magic == SegMagic
  result.first = cast[int64](getU(h, 8, 8))
  result.step = int(getU(h, 16, 4))
  result.slots = int(getU(h, 20, 4))
  result.digest = getU(h, 24, 8)
  result.count = int(getU(f, 8, 4))
  result.indexOff = int64(getU(f, 0, 8))
  if result.step <= 0 or result.indexOff < HdrLen or
      result.indexOff + int64(result.count) * IdxLen != size - FtrLen:
    discard posix.close(result.fd)
    raise newException(IOError, "bad footer in " & path)

proc close*(t: var TableFile) =
  if t.fd >= 0: discard posix.close(t.fd)
  t.fd = -1

type Cursor = object        ## reads the index of a table file in order
  t: TableFile
  buf: array[85 * IdxLen, byte]
  have, at, next: int
  cur: IdxEntry
  done: bool

proc advance(c: var Cursor) =
  if c.at >= c.have:
    let left = c.t.count - c.next
    if left <= 0:
      c.done = true
      return
    let n = min(left, 85)
    if not preadAll(c.t.fd, c.buf.toOpenArray(0, n * IdxLen - 1),
                    c.t.indexOff + int64(c.next) * IdxLen):
      raise newException(IOError, "index read failed in " & c.t.path)
    c.have = n
    c.at = 0
    c.next += n
  let o = c.at * IdxLen
  c.cur = IdxEntry(id: uint32(getU(c.buf, o, 4)), off: uint32(getU(c.buf, o + 4, 4)),
                   len: uint32(getU(c.buf, o + 8, 4)))
  inc c.at

proc readPayload(t: TableFile, e: IdxEntry, buf: var seq[byte]) =
  buf.setLen int(e.len)
  if e.len > 0 and not preadAll(t.fd, buf, int64(e.off)):
    raise newException(IOError, "payload read failed in " & t.path)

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

# ---------------------------------------------------------------- table writer

type TableWriter = object
  w: FileWriter
  index: seq[byte]
  count: int
  tmp, final: string
  digest: uint64

proc beginTable(final, magic: string, first: int64, step, slots: int): TableWriter =
  result.final = final
  result.tmp = final & ".tmp"
  result.w = openWriter(result.tmp)
  result.w.add header(magic, first, step, slots)

proc addEntry(t: var TableWriter, id: int, payload: openArray[byte]) =
  t.index.putU(uint64(id), 4)
  t.index.putU(uint64(t.w.pos), 4)
  t.index.putU(uint64(payload.len), 4)
  t.w.add payload
  inc t.count

proc endTable(t: var TableWriter, tag: string, written: var int64): bool =
  let indexOff = t.w.pos
  t.w.add t.index
  var ftr: seq[byte]
  ftr.putU(uint64(indexOff), 8)
  ftr.putU(uint64(t.count), 4)
  for c in tag: ftr.add byte(c)
  t.w.add ftr
  if t.digest != 0 and t.w.ok:
    if not writeAllFd(t.w.fd, t.w.buf): t.w.ok = false
    t.w.buf.setLen 0
    var d: seq[byte]
    d.putU(t.digest, 8)
    if pwrite(t.w.fd, d[0].addr, 8, Off(24)) != 8: t.w.ok = false
  if not t.w.finish(): return false
  written += t.w.pos
  try:
    moveFile(t.tmp, t.final)           # rename(2) within one file system
  except OSError:
    return false
  syncDir(t.final.parentDir)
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
      discard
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

# ---------------------------------------------------------------- keys

proc readKeys(path: string, each: proc (id: int32, key: string) {.gcsafe.}) =
  if not fileExists(path): return
  let data = cast[seq[byte]](readFile(path))
  var p = 0
  while p + 6 <= data.len:
    let id = int32(getU(data, p, 4))
    let n = int(getU(data, p + 4, 2))
    if p + 6 + n > data.len: break          # torn tail: ignored
    each(id, cast[string](data[p + 6 ..< p + 6 + n]))
    p += 6 + n

proc keyNames*(dir: string): Table[int32, string] =
  var t: Table[int32, string]
  readKeys(dir / "keys.log", proc (id: int32, key: string) = t[id] = key)
  t

proc podOfKey(key: string): string =
  ## "namespace \x1f pod" of a pod or container series, "" otherwise.
  let f = key.split('\x1f')
  if f.len == 5 and f[3].len > 0: podKey(f[2], f[3]) else: ""

proc podIndex(s: var Store, pk: string): int32 =
  if pk.len == 0: return -1
  let h = hash(pk)
  result = s.podIdx.getOrDefault(h, -1)
  if result < 0:
    result = int32(s.pods.len)
    s.podIdx[h] = result
    s.pods.add pk

proc idFor(s: var Store, key: string): int32 =
  let h = hash(key)
  result = s.ids.getOrDefault(h, -1)
  if result >= 0: return
  result = int32(s.ids.len)
  s.ids[h] = result
  s.hashes.add keyHash(key)
  s.seriesPod.add s.podIndex(podOfKey(key))
  var rec: seq[byte]
  rec.putU(uint64(result), 4)
  rec.putU(uint64(key.len), 2)
  for c in key: rec.add byte(c)
  if s.keysFd < 0 or not writeAllFd(s.keysFd, rec): inc s.writeErrors
  s.headVals.setLen (int(result) + 1) * s.windowSlots
  s.headMask.setLen int(result) + 1

# ---------------------------------------------------------------- store

proc newStore*(dir: string, windowSlots: int, levels: seq[LevelSpec]): Store =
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
  createDir(dir)
  for i in 0 ..< levels.len: createDir(levelDir(dir, i))
  result = Store(dir: dir, windowSlots: windowSlots, levels: levels, keysFd: -1)
  var ids: Table[Hash, int32]
  var hashes: seq[uint64]
  var podKeys: seq[string]
  readKeys(dir / "keys.log", proc (id: int32, key: string) =
    ids[hash(key)] = id
    if int(id) >= hashes.len:
      hashes.setLen int(id) + 1
      podKeys.setLen int(id) + 1
    hashes[id] = keyHash(key)
    podKeys[id] = podOfKey(key))
  result.ids = ids
  result.hashes = hashes
  for pk in podKeys: result.seriesPod.add result.podIndex(pk)
  result.keysFd = posix.open(cstring(dir / "keys.log"), O_WRONLY or O_CREAT or O_APPEND, 0o640)
  result.headVals.setLen ids.len * windowSlots
  result.headMask.setLen ids.len

proc step*(s: Store): int = s.levels[0].step

proc seriesCount*(s: Store): int = s.ids.len

proc seriesId*(s: var Store, key: string): int32 =
  ## The local id of a key, added to keys.log when it is new.
  s.idFor(key)

proc hashOf*(s: Store, id: int32): uint64 =
  if id >= 0 and int(id) < s.hashes.len: s.hashes[id] else: 0

proc hashOfAll*(s: Store): seq[uint64] = s.hashes
  ## id -> keyHash of every series (a copy).

proc setOwners*(s: var Store, listed: openArray[(string, string, Owner)]) =
  ## The owners from a listing of pods (namespace, pod, owner). Owners of
  ## pods that are not listed any more are kept while the head window holds
  ## their series, then dropped: a window file keeps what it needs.
  var t: Table[int32, Owner]
  for id, m in s.headMask:
    if m != 0:
      let p = s.seriesPod[id]
      if p >= 0 and p in s.owners: t[p] = s.owners[p]
  for (ns, pod, o) in listed: t[s.podIndex(podKey(ns, pod))] = o
  s.owners = t

proc knowsOwner*(s: Store, ns, pod: string): bool =
  let p = s.podIdx.getOrDefault(hash(podKey(ns, pod)), -1)
  p >= 0 and p in s.owners

proc packOwners(t: OwnerTable, sealed: bool): seq[byte] =
  let raw = encodeOwners(t)
  if not sealed: return raw
  result.putU(uint64(raw.len), 4)
  result.add zstdCompress(raw)

proc unpackOwners(payload: openArray[byte], sealed: bool, t: var OwnerTable) =
  if not sealed:
    decodeOwners(payload, t)
    return
  if payload.len < 4: raise newException(ValueError, "short owner entry")
  let n = int(getU(payload, 0, 4))
  if n > 16 shl 20: raise newException(ValueError, "owner table too large")
  decodeOwners(zstdDecompress(payload.toOpenArray(4, payload.len - 1), n), t)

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
  s.headVals[int(id) * s.windowSlots + int(off)] = value
  s.headMask[id] = s.headMask[id] or (1'u64 shl off)
  inc s.added

proc writeWindow(s: var Store): bool =
  ## The head window as one level-0 window file.
  var any = false
  for m in s.headMask:
    if m != 0:
      any = true
      break
  if not any: return true
  let final = levelDir(s.dir, 0) / ("w-" & $s.window & "-" & stamp() & ".rw")
  var tw = beginTable(final, WinMagic, s.window, s.step, s.windowSlots)
  if not tw.w.ok: return false
  var present = newSeq[bool](s.windowSlots)
  var vals: seq[float64]
  for id in 0 ..< s.headMask.len:
    let m = s.headMask[id]
    if m == 0: continue
    vals.setLen 0
    for j in 0 ..< s.windowSlots:
      present[j] = ((m shr j) and 1) == 1
      if present[j]: vals.add s.headVals[id * s.windowSlots + j]
    tw.addEntry(id, packEntry(@[encodeBlock(present, vals)]))
    tw.digest += seriesDigest(s.hashes[id], presenceBits(present))
  var ot: OwnerTable
  for id in 0 ..< s.headMask.len:
    if s.headMask[id] != 0:
      let p = s.seriesPod[id]
      if p >= 0 and p in s.owners: ot[s.pods[p]] = s.owners[p]
  if ot.len > 0:
    tw.addEntry(int(OwnersId), packOwners(ot, false))
    tw.digest += ownersDigest(ot)
  if tw.digest == 0: tw.digest = 1
  tw.endTable("RSWE", s.bytesWritten)

proc sealSpan(s: var Store, li: int, span: int64, windows: seq[string]): bool =
  ## Merges the window files of one span of level `li` into a segment, writes
  ## the aggregates of the span into the next level, deletes the windows.
  let lv = s.levels[li]
  let n = lv.spanSlots
  var cursors: seq[Cursor]
  # A window of a span that is already sealed (a repair patch) is merged
  # with the segment; the segment goes first, so the windows win per slot.
  let old = levelDir(s.dir, li) / ("s-" & $span & ".rs")
  if fileExists(old):
    try:
      var c = Cursor(t: openTable(old))
      c.advance()
      cursors.add c
    except IOError:
      inc s.writeErrors          # never replace a segment we cannot read
      return false
  for p in windows:
    try:
      var c = Cursor(t: openTable(p))
      c.advance()
      cursors.add c
    except IOError:
      inc s.writeErrors          # a damaged window file stays for a look
  var seg = beginTable(levelDir(s.dir, li) / ("s-" & $span & ".rs"), SegMagic,
                       span, lv.step, n)
  if not seg.w.ok: return false
  let next = li + 1 < s.levels.len
  var nxt: TableWriter
  var ratio, outSlots: int
  if next:
    let nl = s.levels[li + 1]
    ratio = nl.step div lv.step
    outSlots = n div ratio
    nxt = beginTable(levelDir(s.dir, li + 1) / ("w-" & $(span div ratio) & "-" &
                     stamp() & ".rw"), WinMagic, span div ratio, nl.step, outSlots)
    if not nxt.w.ok: return false
  var vals: seq[seq[float64]]            # per block: values ...
  var has: seq[seq[bool]]                # ... and presence, over the span
  var payload: seq[byte]
  var blocks: Blocks
  while true:
    var minId = high(uint32)
    for c in cursors:
      if not c.done: minId = min(minId, c.cur.id)
    if minId == high(uint32): break
    if minId == OwnersId:                  # the owner tables: their union
      var ot: OwnerTable
      for c in cursors.mitems:
        if c.done or c.cur.id != OwnersId: continue
        readPayload(c.t, c.cur, payload)
        try:
          unpackOwners(payload, c.t.sealed, ot)
        except ValueError:
          inc s.writeErrors
        c.advance()
      if ot.len > 0:
        seg.addEntry(int(OwnersId), packOwners(ot, true))
        seg.digest += ownersDigest(ot)
        if next: nxt.addEntry(int(OwnersId), packOwners(ot, false))
      continue
    var nb = 0
    for c in cursors.mitems:
      if c.done or c.cur.id != minId: continue
      readPayload(c.t, c.cur, payload)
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
    seg.addEntry(int(minId), zstdCompress(packEntry(outBlocks)))
    seg.digest += seriesDigest(s.hashOf(int32(minId)), presenceBits(has[0]))
    if next:
      # last, min, max, avg over `ratio` slots; from raw values (one block)
      # or from the same aggregate of the level below (four blocks)
      var aggBlocks: seq[seq[byte]]
      var anyOut = false
      for a in 0 .. 3:
        let b = if nb == 1: 0 else: a
        var pres = newSeq[bool](outSlots)
        var outV: seq[float64]
        for o in 0 ..< outSlots:
          var cnt = 0
          var last, mn, mx, sum: float64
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
          if cnt > 0:
            pres[o] = true
            outV.add(case a
              of 0: last
              of 1: mn
              of 2: mx
              else: sum / float64(cnt))
        if outV.len > 0: anyOut = true
        aggBlocks.add encodeBlock(pres, outV)
      if anyOut: nxt.addEntry(int(minId), packEntry(aggBlocks))
  for c in cursors.mitems: c.t.close()
  if seg.digest == 0: seg.digest = 1          # 0 means "not recorded"
  if not seg.endTable("RSSE", s.bytesWritten): return false
  if next and not nxt.endTable("RSWE", s.bytesWritten): return false
  for p in windows: removeFile(p)
  inc s.sealedSpans
  true

proc maintain*(s: var Store, nowSeconds: int64) =
  ## For every level, from the lowest: seals each finished span that still has
  ## window files, and deletes segments older than the retention.
  for li, lv in s.levels:
    let current = spanStart(lv.spanSlots, nowSeconds div lv.step)
    var bySpan: OrderedTable[int64, seq[string]]
    for (k, first, path) in tableFiles(levelDir(s.dir, li)):
      let sp = spanStart(lv.spanSlots, first)
      if k == 'w' and sp < current:
        bySpan.mgetOrPut(sp, @[]).add path
      elif k == 's' and lv.retentionSpans > 0 and
          first < current - int64(lv.retentionSpans) * lv.spanSlots:
        removeFile(path)
        inc s.deletedSegments
    for span, files in bySpan:
      if not s.sealSpan(li, span, files): inc s.writeErrors

proc flush*(s: var Store) =
  ## Writes the head window, moves the window on and seals finished spans.
  if s.window == 0: return
  if not s.writeWindow(): inc s.writeErrors
  for i in 0 ..< s.headMask.len: s.headMask[i] = 0
  s.window += s.windowSlots
  inc s.flushes
  s.maintain(s.window * s.step)

proc writePatch*(s: var Store, level: int, first: int64, slots: int,
                 entries: var seq[(int32, seq[bool], seq[float64])],
                 owners: OwnerTable = initTable[string, Owner]()): bool =
  ## A window file of level `level` that starts at `first`: the repair path
  ## puts the slots it filled and the owners it lacked there. It is merged
  ## with the rest of its span when the span is sealed (again).
  if entries.len == 0 and owners.len == 0: return true
  entries.sort(proc (a, b: (int32, seq[bool], seq[float64])): int = cmp(a[0], b[0]))
  let final = levelDir(s.dir, level) / ("w-" & $first & "-" & stamp() & ".rw")
  var tw = beginTable(final, WinMagic, first, s.levels[level].step, slots)
  if not tw.w.ok: return false
  for (id, present, vals) in entries:
    tw.addEntry(int(id), packEntry(@[encodeBlock(present, vals)]))
  if owners.len > 0: tw.addEntry(int(OwnersId), packOwners(owners, false))
  tw.endTable("RSWE", s.bytesWritten)

proc close*(s: var Store) =
  if s.keysFd >= 0:
    discard fdatasync(s.keysFd)
    discard posix.close(s.keysFd)
    s.keysFd = -1

# ---------------------------------------------------------------- reading

iterator entries*(t: TableFile): IdxEntry =
  var c = Cursor(t: t)
  c.advance()
  while not c.done:
    yield c.cur
    c.advance()

proc readEntry*(t: TableFile, e: IdxEntry, buf: var seq[byte]) = readPayload(t, e, buf)

proc idOf*(dir, key: string): int32 =
  result = -1
  for i, k in keyNames(dir):
    if k == key: return i

proc findEntry*(t: TableFile, id: uint32, e: var IdxEntry): bool =
  ## Binary search of the index (sorted by id); reads O(log n) index entries.
  var lo = 0
  var hi = t.count - 1
  var buf: array[IdxLen, byte]
  while lo <= hi:
    let mid = (lo + hi) div 2
    if not preadAll(t.fd, buf, t.indexOff + int64(mid) * IdxLen):
      raise newException(IOError, "index read failed in " & t.path)
    let got = uint32(getU(buf, 0, 4))
    if got == id:
      e = IdxEntry(id: got, off: uint32(getU(buf, 4, 4)), len: uint32(getU(buf, 8, 4)))
      return true
    if got < id: lo = mid + 1 else: hi = mid - 1
  false

proc history*(dir: string, id: int32, level = 0, agg = 0,
              fromS = low(int64), toS = high(int64)): seq[(int64, float64)] =
  ## (unix seconds, value) of one series on one level within [fromS, toS],
  ## oldest first; when files overlap, the later file wins. On a level above
  ## 0, `agg` picks last, min, max or avg (see AggNames).
  if id < 0: return
  var payload: seq[byte]
  var blocks: Blocks
  var e: IdxEntry
  for (kind, first, path) in tableFiles(levelDir(dir, level)):
    var t = openTable(path)
    defer: t.close()
    if (t.first + t.slots) * t.step <= fromS or t.first * t.step > toS: continue
    if not t.findEntry(uint32(id), e): continue
    readPayload(t, e, payload)
    decodeEntry(t, payload, blocks)
    let b = if blocks.len == 1: 0 else: agg
    if b >= blocks.len: continue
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

proc history*(dir, key: string, level = 0, agg = 0,
              fromS = low(int64), toS = high(int64)): seq[(int64, float64)] =
  history(dir, idOf(dir, key), level, agg, fromS, toS)

# ---------------------------------------------------------------- ranges

type
  SeriesProc* = proc (id: uint32, present: seq[bool], vals: seq[float64]) {.closure, gcsafe.}
  HashProc* = proc (id: uint32): uint64 {.closure, gcsafe.}

proc rangeFiles(dir: string, level: int, first: int64, slots: int): seq[TableFile] =
  ## Open files of a level that hold slots of [first, first + slots), in the
  ## order of tableFiles (a later one wins).
  for (kind, f, path) in tableFiles(levelDir(dir, level)):
    var t = openTable(path)
    if t.first < first + slots and t.first + t.slots > first: result.add t
    else: t.close()

proc mergeRange*(dir: string, level: int, first: int64, slots: int,
                 onSeries: SeriesProc, owners: var OwnerTable) =
  ## Every series with a slot in [first, first + slots) of a level, merged
  ## over the files that hold the range (a later file wins per slot), one
  ## series at a time in id order, with `present` cut to the range; and the
  ## union of their owner tables. Level 0 only (one block per entry).
  doAssert level == 0
  var cursors: seq[Cursor]
  for t in rangeFiles(dir, level, first, slots):
    var c = Cursor(t: t)
    c.advance()
    cursors.add c
  defer:
    for c in cursors.mitems: c.t.close()
  var payload: seq[byte]
  var blocks: Blocks
  var has = newSeq[bool](slots)
  var vals = newSeq[float64](slots)
  while true:
    var minId = high(uint32)
    for c in cursors:
      if not c.done: minId = min(minId, c.cur.id)
    if minId == high(uint32): break
    if minId == OwnersId:
      for c in cursors.mitems:
        if c.done or c.cur.id != OwnersId: continue
        readPayload(c.t, c.cur, payload)
        unpackOwners(payload, c.t.sealed, owners)
        c.advance()
      continue
    for i in 0 ..< slots: has[i] = false
    var any = false
    for c in cursors.mitems:
      if c.done or c.cur.id != minId: continue
      readPayload(c.t, c.cur, payload)
      decodeEntry(c.t, payload, blocks)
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
    onSeries(minId, has, vs)

proc rangeDigest*(dir: string, level: int, first: int64, slots: int,
                  hashOf: HashProc): uint64 =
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
  mergeRange(dir, level, first, slots, proc (id: uint32, present: seq[bool],
             vals: seq[float64]) {.gcsafe.} =
    d += seriesDigest(hashOf(id), presenceBits(present)), owners)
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
      discard                      # a damaged file is not offered
  seen

proc ownersIn*(dir: string, level: int, fromS, toS: int64): OwnerTable =
  ## The union of the owner tables of the files of a level that hold any
  ## time of [fromS, toS].
  var e: IdxEntry
  var payload: seq[byte]
  for (kind, f, path) in tableFiles(levelDir(dir, level)):
    var t: TableFile
    try:
      t = openTable(path)
    except IOError:
      continue
    defer: t.close()
    if (t.first + t.slots) * t.step <= fromS or t.first * t.step > toS: continue
    if not t.findEntry(OwnersId, e): continue
    readPayload(t, e, payload)
    try:
      unpackOwners(payload, t.sealed, result)
    except ValueError:
      discard
