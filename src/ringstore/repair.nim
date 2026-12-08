## Replica repair: a replica fills the slots it has empty from a peer, and
## never changes a slot it has.
##
## Series are named by `keyHash` (local ids differ between replicas). Every
## sealed segment carries a presence digest: the sum of `seriesDigest` over its
## series, so two replicas with the same slots filled have the same digest
## whatever their values. A pass, per peer:
##
## 1. `GET /v1/repair/spans?level=0` — "<span> <digest>" per sealed segment.
##    Spans the peer has with another digest than ours (or that we lack) and
##    that we keep (sealed here, not past retention) are queued.
## 2. Per queued span, `GET /v1/repair/presence?level=0&span=S` — one line
##    "<key hash> <presence bits>" per series of the peer's segment. Series
##    with a slot the peer has and we do not are wanted.
## 3. `GET /v1/repair/fetch?level=0&span=S&keys=H,H,...` in batches — one line
##    "<key hash> <entry> <key>" per series: the peer's segment entry as it is
##    on disk (zstd), and the key with fields separated by tabs.
## The slots we lacked go into a patch window file of that span; `maintain`
## then seals the span again from the old segment and the patch, which also
## writes new aggregates one level up (and seals that level again when its
## span is already sealed). Hashes, bits and entries are lower-case hex.
##
## Only level 0 is repaired; the levels above follow from it. A span is
## repaired once it is sealed on both sides (2 h after its start by default).

import std/[algorithm, os, sequtils, strutils, tables]
import store

type
  LineProc* = proc (line: openArray[char]) {.closure.}
  Getter* = proc (path: string, onLine: LineProc): int {.closure.}
    ## GET `path` on a peer, the body line by line; returns the HTTP status.
  RepairError* = object of CatchableError
  EmitProc* = proc (line: string) {.closure, gcsafe.}

const FetchBatch* = 100       ## series per fetch request (keeps the query short)

# ---------------------------------------------------------------- hex

proc hex16*(x: uint64): string = toHex(x, 16).toLowerAscii

proc bytesHex*(b: openArray[byte]): string =
  const digits = "0123456789abcdef"
  result = newString(b.len * 2)
  for i, x in b:
    result[2 * i] = digits[int(x shr 4)]
    result[2 * i + 1] = digits[int(x and 15)]

proc hexBytes*(s: openArray[char]): seq[byte] =
  if s.len mod 2 != 0: raise newException(ValueError, "odd hex length")
  result = newSeq[byte](s.len div 2)
  for i in 0 ..< result.len:
    result[i] = byte(parseHexInt(s[2 * i] & s[2 * i + 1]))

proc parseHash(s: string): uint64 =
  if s.len != 16: raise newException(ValueError, "bad key hash " & s)
  fromHex[uint64](s)

proc toStr(l: openArray[char]): string =
  result = newString(l.len)
  for i, ch in l: result[i] = ch

# ---------------------------------------------------------------- serving side

proc segmentPath*(dir: string, level: int, span: int64): string =
  levelDir(dir, level) / ("s-" & $span & ".rs")

proc idHashes(dir: string): Table[uint32, uint64] =
  for id, key in keyNames(dir): result[uint32(id)] = keyHash(key)

proc spanLines*(dir: string, level: int, emit: EmitProc) =
  ## "<first slot of span> <digest>" for every sealed segment of a level.
  for (kind, first, path) in tableFiles(levelDir(dir, level)):
    if kind != 's': continue
    var t: TableFile
    try:
      t = openTable(path)
    except IOError:
      continue                   # a damaged segment is not offered
    emit($first & " " & hex16(t.digest))
    t.close()

proc presenceLines*(dir: string, level: int, span: int64, emit: EmitProc) =
  ## "<key hash> <presence bits>" for every series of one segment.
  let path = segmentPath(dir, level, span)
  if not fileExists(path): return
  let hs = idHashes(dir)
  var t = openTable(path)
  defer: t.close()
  var payload: seq[byte]
  var blocks: Blocks
  for e in t.entries:
    if e.id notin hs: continue   # key not in keys.log (torn tail): not offered
    t.readEntry(e, payload)
    t.decodeEntry(payload, blocks)
    emit(hex16(hs[e.id]) & " " & bytesHex(presenceBits(blocks[0].present)))

proc fetchLines*(dir: string, level: int, span: int64, wanted: openArray[uint64],
                 emit: EmitProc) =
  ## "<key hash> <entry> <key>" for the wanted series of one segment.
  let path = segmentPath(dir, level, span)
  if not fileExists(path): return
  var want: Table[uint64, bool]
  for h in wanted: want[h] = true
  var names: Table[uint32, (uint64, string)]
  for id, key in keyNames(dir):
    let h = keyHash(key)
    if h in want: names[uint32(id)] = (h, key)
  var t = openTable(path)
  defer: t.close()
  var payload: seq[byte]
  for e in t.entries:
    if e.id notin names: continue
    t.readEntry(e, payload)
    let (h, key) = names[e.id]
    emit(hex16(h) & " " & bytesHex(payload) & " " & key.replace('\x1f', '\t'))

# ---------------------------------------------------------------- repairing side

proc localDigest*(s: Store, level: int, span: int64): uint64 =
  ## Digest of our segment of a span; 0 when there is none or it is unreadable.
  let path = segmentPath(s.dir, level, span)
  if not fileExists(path): return 0
  try:
    var t = openTable(path)
    result = t.digest
    t.close()
  except IOError:
    result = 0

proc keptSpans*(s: Store, level: int, nowSeconds: int64): (int64, int64) =
  ## [oldest, current): the spans of a level we seal and still keep.
  let lv = s.levels[level]
  let current = spanStart(lv.spanSlots, nowSeconds div lv.step)
  let oldest = if lv.retentionSpans > 0: current - int64(lv.retentionSpans) * lv.spanSlots
               else: low(int64)
  (oldest, current)

proc remoteSpans*(get: Getter, level = 0): seq[(int64, uint64)] =
  var res: seq[(int64, uint64)]
  var bad = ""
  let status = get("/v1/repair/spans?level=" & $level, proc (l: openArray[char]) =
    let f = toStr(l).splitWhitespace
    try:
      if f.len != 2: raise newException(ValueError, "")
      res.add (parseBiggestInt(f[0]), parseHash(f[1]))
    except ValueError:
      bad = toStr(l))
  if status != 200: raise newException(RepairError, "spans: HTTP " & $status)
  if bad.len > 0: raise newException(RepairError, "spans: bad line " & bad)
  res

type LocalSpan = object
  t: TableFile
  open: bool
  byHash: seq[(uint64, IdxEntry)]          # sorted by key hash

proc openLocal(s: Store, level: int, span: int64): LocalSpan =
  let path = segmentPath(s.dir, level, span)
  if not fileExists(path): return
  result.t = openTable(path)
  result.open = true
  for e in result.t.entries: result.byHash.add (s.hashOf(int32(e.id)), e)
  result.byHash.sort(proc (a, b: (uint64, IdxEntry)): int = cmp(a[0], b[0]))

proc presence(l: LocalSpan, kh: uint64, slots: int): seq[bool] =
  ## Our presence of a series in the span (all false when we lack it).
  result = newSeq[bool](slots)
  if not l.open: return
  let i = l.byHash.lowerBound(kh, proc (a: (uint64, IdxEntry), k: uint64): int = cmp(a[0], k))
  if i >= l.byHash.len or l.byHash[i][0] != kh: return
  var payload: seq[byte]
  var blocks: Blocks
  l.t.readEntry(l.byHash[i][1], payload)
  l.t.decodeEntry(payload, blocks)
  for j, p in blocks[0].present:
    if j < slots: result[j] = p

proc repairSpan*(s: var Store, get: Getter, span: int64, level = 0,
                 filled, added: var int) =
  ## Fills our empty slots of one sealed span from a peer; patch window files
  ## are written, `maintain` seals them in. Raises RepairError (or the
  ## transport's error) on a bad answer; patches already written stay.
  doAssert level == 0, "only level 0 is repaired"
  let n = s.levels[level].spanSlots
  var local = openLocal(s, level, span)
  defer:
    if local.open: local.t.close()
  # 2. presence
  var wanted: seq[uint64]
  var bad = ""
  let st = get("/v1/repair/presence?level=" & $level & "&span=" & $span,
    proc (l: openArray[char]) =
      try:
        let f = toStr(l).splitWhitespace
        if f.len != 2: raise newException(ValueError, "")
        let kh = parseHash(f[0])
        let bits = hexBytes(f[1])
        if bits.len != (n + 7) div 8: raise newException(ValueError, "")
        let mine = presenceBits(local.presence(kh, n))
        for i in 0 ..< bits.len:
          if (bits[i] and not mine[i]) != 0:
            wanted.add kh
            break
      except ValueError:
        bad = toStr(l))
  if st != 200: raise newException(RepairError, "presence: HTTP " & $st)
  if bad.len > 0: raise newException(RepairError, "presence: bad line " & bad)
  # 3. fetch in batches; each batch is one patch window file
  var at = 0
  while at < wanted.len:
    let batch = wanted[at ..< min(at + FetchBatch, wanted.len)]
    at += batch.len
    var rows: seq[(uint64, seq[byte], string)]
    let st2 = get("/v1/repair/fetch?level=" & $level & "&span=" & $span & "&keys=" &
                  batch.mapIt(hex16(it)).join(","),
      proc (l: openArray[char]) =
        try:
          let line = toStr(l)
          let a = line.find(' ')
          let b = line.find(' ', a + 1)
          if a < 0 or b < 0: raise newException(ValueError, "")
          rows.add (parseHash(line[0 ..< a]), hexBytes(line.toOpenArray(a + 1, b - 1)),
                    line[b + 1 .. ^1].replace('\t', '\x1f'))
        except ValueError:
          bad = toStr(l))
    if st2 != 200: raise newException(RepairError, "fetch: HTTP " & $st2)
    if bad.len > 0: raise newException(RepairError, "fetch: bad line " & bad)
    var patch: seq[(int32, seq[bool], seq[float64])]
    let peerTable = TableFile(sealed: true, path: "peer", fd: -1)
    var blocks: Blocks
    for (kh, payload, key) in rows:
      if keyHash(key) != kh or kh notin batch:
        raise newException(RepairError, "fetch: key does not match its hash")
      peerTable.decodeEntry(payload, blocks)
      if blocks.len != 1 or blocks[0].present.len != n:
        raise newException(RepairError, "fetch: entry is not one level-0 span")
      let mine = local.presence(kh, n)
      var pres = newSeq[bool](n)
      var vals: seq[float64]
      var k = 0
      for j in 0 ..< n:
        if blocks[0].present[j]:
          if not mine[j]:
            pres[j] = true
            vals.add blocks[0].vals[k]
          inc k
      if vals.len == 0: continue
      let before = s.seriesCount
      let id = s.seriesId(key)
      if s.seriesCount > before: inc added
      filled += vals.len
      patch.add (id, pres, vals)
    if not s.writePatch(level, span, n, patch):
      raise newException(RepairError, "cannot write a patch window")

# ---------------------------------------------------------------- passes

type
  RepairState* = object
    ## What a replica remembers between passes, per peer and span: the two
    ## digests last seen, so a span is not asked for again until one changes.
    seen: Table[(string, int64), (uint64, uint64)]
    queue*: seq[(string, int64, uint64)]   ## peer, span, peer's digest
    passes*, spansChecked*, spansRepaired*, slotsFilled*, seriesAdded*, errors*: int

proc plan*(r: var RepairState, s: Store, peer: string, get: Getter, nowSeconds: int64) =
  ## Step 1 against one peer: queues the spans worth a look.
  let (oldest, current) = s.keptSpans(0, nowSeconds)
  for (span, d) in remoteSpans(get):
    if span < oldest or span >= current: continue
    let mine = s.localDigest(0, span)
    if d != 0 and d == mine: continue
    if r.seen.getOrDefault((peer, span), (0'u64, 0'u64)) == (d, mine) and mine != 0:
      continue
    var queued = false
    for q in r.queue:
      if q[0] == peer and q[1] == span: queued = true
    if not queued: r.queue.add (peer, span, d)

proc work*(r: var RepairState, s: var Store, peer: string, span: int64,
           remoteDigest: uint64, get: Getter, nowSeconds: int64) =
  ## Steps 2 and 3 for one queued span, then seals it again.
  var filled, added: int
  s.repairSpan(get, span, 0, filled, added)
  s.maintain(nowSeconds)
  inc r.spansChecked
  if filled > 0: inc r.spansRepaired
  r.slotsFilled += filled
  r.seriesAdded += added
  r.seen[(peer, span)] = (remoteDigest, s.localDigest(0, span))
