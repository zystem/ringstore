## Replica repair: a replica fills the slots it has empty, and the owners of
## pods it lacks, from a peer, and never changes a slot or an owner it has.
##
## The unit of repair is a range of level-0 slots that is one file or a set
## of files on the peer: a sealed span (2 h by default) or a window of the
## open span (--window-slots, 1 min by default), with the patches written
## into it. Series are named by `keyHash`, in the files and on the wire.
## Every unit has a presence digest over its series and its owner table
## (store.nim), so two replicas with the same slots and owners have the same
## digest whatever their values. A file of ours that fails a check is moved
## aside (store.nim, `quarantine`), and its range is then repaired like an
## empty one. A pass, per peer:
##
## 1. `GET /v1/repair/units?level=0` — "<first> <slots> <digest>" per unit.
##    Units with another digest than ours over the same range, that we have
##    flushed already and still keep, are queued, the newest first.
## 2. Per queued unit, `GET /v1/repair/presence?level=0&first=F&slots=N` —
##    "<key hash> <presence bits>" per series of the unit and
##    "owner <namespace> <pod> <kind> <name>" per owner record. Series with a
##    slot the peer has and we do not are wanted; owners we lack are taken.
## 3. `GET /v1/repair/fetch?level=0&first=F&slots=N&keys=H,H,...` in batches
##    — "<key hash> <entry> <key>" per series: the series over the range
##    (zstd), and the key with fields separated by tabs.
## What we lacked goes into a patch window file of that range. A patch of a
## window stays until its span is sealed; a patch of a sealed span makes
## `maintain` seal the span again (which also rebuilds the aggregates one
## level up). Hashes, bits and entries are lower-case hex.
##
## Only level 0 is repaired; the levels above follow from it.

import std/[algorithm, sequtils, sets, strutils, tables]
import store, owners

type
  LineProc* = proc (line: openArray[char]) {.closure.}
  Getter* = proc (path: string, onLine: LineProc): int {.closure.}
    ## GET `path` on a peer, the body line by line; returns the HTTP status.
  RepairError* = object of CatchableError
  StepOutOfTime* = object of CatchableError
    ## The step has no time left for the next request. Not a fault: what was
    ## patched stays, and the unit goes on in the next step.
  EmitProc* = proc (line: string) {.closure, gcsafe.}

const FetchBatch* = 400       ## series per fetch request: 17 bytes each in the query, 6.8 KB of the 8 KiB MaxHeader of server.nim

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

proc unitLines*(dir: string, level: int, emit: EmitProc) =
  ## "<first> <slots> <digest>" for every unit of a level.
  for (first, slots) in units(dir, level):
    try:
      emit($first & " " & $slots & " " & hex16(rangeDigest(dir, level, first, slots)))
    except IOError, ValueError:
      # a damaged unit is not offered
      stderr.writeLine "repair: unit ", first, " of level ", level, " is damaged, not offered: ",
                       getCurrentExceptionMsg()

proc presenceLines*(dir: string, level: int, first: int64, slots: int, emit: EmitProc) =
  ## "<key hash> <presence bits>" for every series of a range, then
  ## "owner <namespace> <pod> <kind> <name>" for every owner record.
  var ot: OwnerTable
  mergeRange(dir, level, first, slots, proc (kh: uint64, key: string,
             present: seq[bool], vals: seq[float64]) {.gcsafe.} =
    emit(hex16(kh) & " " & bytesHex(presenceBits(present))), ot)
  for k, o in ot:
    emit("owner " & k.replace('\x1f', ' ') & " " & o.kind & " " & o.name)

proc fetchLines*(dir: string, level: int, first: int64, slots: int,
                 wanted: openArray[uint64], emit: EmitProc) =
  ## "<key hash> <entry> <key>" for the wanted series of a range.
  var want: HashSet[uint64]
  for h in wanted: want.incl h
  var ot: OwnerTable
  mergeRange(dir, level, first, slots, proc (kh: uint64, key: string,
             present: seq[bool], vals: seq[float64]) {.gcsafe.} =
    emit(hex16(kh) & " " & bytesHex(seriesEntry(present, vals)) & " " &
         key.replace('\x1f', '\t')), ot, want, filtered = true)

# ---------------------------------------------------------------- repairing side

proc keptSpans*(s: Store, level: int, nowSeconds: int64): (int64, int64) =
  ## [oldest, current): the first slots of the spans we seal and still keep.
  let lv = s.levels[level]
  let current = spanStart(lv.spanSlots, nowSeconds div lv.step)
  let oldest = if lv.retentionSpans > 0: current - int64(lv.retentionSpans) * lv.spanSlots
               else: low(int64)
  (oldest, current)

proc localDigest*(s: Store, first: int64, slots: int): uint64 =
  ## Our digest over a range of level 0 (0 when we hold nothing there).
  rangeDigest(s.dir, 0, first, slots)

proc remoteUnits*(get: Getter, level = 0): seq[(int64, int, uint64)] =
  var res: seq[(int64, int, uint64)]
  var bad = ""
  let status = get("/v1/repair/units?level=" & $level, proc (l: openArray[char]) =
    let f = toStr(l).splitWhitespace
    try:
      if f.len != 3: raise newException(ValueError, "")
      let slots = parseInt(f[1])
      if slots < 1 or slots > 1024: raise newException(ValueError, "")
      res.add (parseBiggestInt(f[0]), slots, parseHash(f[2]))
    except ValueError:
      bad = toStr(l))
  if status != 200: raise newException(RepairError, "units: HTTP " & $status)
  if bad.len > 0: raise newException(RepairError, "units: bad line " & bad)
  res

type LocalRange = object
  bits: seq[(uint64, seq[byte])]          # key hash, presence bits; by hash
  owners: OwnerTable

proc localRange(s: Store, first: int64, slots: int): LocalRange =
  var bits: seq[(uint64, seq[byte])]
  var ot: OwnerTable
  let each: SeriesProc = proc (kh: uint64, key: string, present: seq[bool],
                              vals: seq[float64]) {.gcsafe.} =
    bits.add((kh, presenceBits(present)))
  mergeRange(s.dir, 0, first, slots, each, ot)
  bits.sort(proc (a, b: (uint64, seq[byte])): int = cmp(a[0], b[0]))
  LocalRange(bits: bits, owners: ot)

proc mine(l: LocalRange, kh: uint64, nbytes: int, found: var bool): seq[byte] =
  let i = l.bits.lowerBound(kh, proc (a: (uint64, seq[byte]), k: uint64): int = cmp(a[0], k))
  found = i < l.bits.len and l.bits[i][0] == kh
  if found: l.bits[i][1] else: newSeq[byte](nbytes)

proc mine(l: LocalRange, kh: uint64, nbytes: int): seq[byte] =
  var found: bool
  l.mine(kh, nbytes, found)

proc repairUnit*(s: var Store, get: Getter, first: int64, slots: int,
                 filled, added, ownersAdded: var int,
                 kinds: var Table[string, int]) =
  ## Fills our empty slots of a range of level 0, and the owners we lack,
  ## from a peer; patch window files are written. Raises RepairError (or the
  ## transport's error) on a bad answer; patches already written stay.
  let nbytes = (slots + 7) div 8
  let local = localRange(s, first, slots)
  # 2. presence and owners
  var wanted: seq[uint64]
  var newOwners: OwnerTable
  var bad = ""
  let st = get("/v1/repair/presence?level=0&first=" & $first & "&slots=" & $slots,
    proc (l: openArray[char]) =
      try:
        let f = toStr(l).splitWhitespace
        if f.len == 5 and f[0] == "owner":
          let k = podKey(f[1], f[2])
          if k notin local.owners: newOwners[k] = (f[3], f[4])
          return
        if f.len != 2: raise newException(ValueError, "")
        let kh = parseHash(f[0])
        let bits = hexBytes(f[1])
        if bits.len != nbytes: raise newException(ValueError, "")
        let have = local.mine(kh, nbytes)
        for i in 0 ..< nbytes:
          if (bits[i] and not have[i]) != 0:
            wanted.add kh
            break
      except ValueError:
        bad = toStr(l))
  if st != 200: raise newException(RepairError, "presence: HTTP " & $st)
  if bad.len > 0: raise newException(RepairError, "presence: bad line " & bad)
  # 3. fetch in batches; each batch is one patch window file (owners go
  # with the first one)
  var at = 0
  var ownersLeft = newOwners
  while at < wanted.len or ownersLeft.len > 0:
    let batch = wanted[at ..< min(at + FetchBatch, wanted.len)]
    at += batch.len
    var rows: seq[(uint64, seq[byte], string)]
    if batch.len > 0:
      let st2 = get("/v1/repair/fetch?level=0&first=" & $first & "&slots=" & $slots &
                    "&keys=" & batch.mapIt(hex16(it)).join(","),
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
    var patch: seq[(string, seq[bool], seq[float64])]
    let peerTable = TableFile(sealed: true, path: "peer", fd: -1)
    var blocks: Blocks
    for (kh, payload, key) in rows:
      if keyHash(key) != kh or kh notin batch:
        raise newException(RepairError, "fetch: key does not match its hash")
      try:
        peerTable.decodeEntry(payload, blocks)
      except ValueError as e:
        raise newException(RepairError, "fetch: " & e.msg)
      if blocks.len != 1 or blocks[0].present.len != slots:
        raise newException(RepairError, "fetch: entry does not cover the range")
      var known: bool
      let have = local.mine(kh, nbytes, known)
      var pres = newSeq[bool](slots)
      var vals: seq[float64]
      var k = 0
      for j in 0 ..< slots:
        if blocks[0].present[j]:
          if ((have[j div 8] shr (j mod 8)) and 1) == 0:
            pres[j] = true
            vals.add blocks[0].vals[k]
          inc k
      if vals.len == 0: continue
      if not known: inc added                     # a series we had none of here
      filled += vals.len
      let sep = key.find('\x1f')
      kinds.mgetOrPut(if sep > 0: key[0 ..< sep] else: "other", 0) += vals.len
      patch.add (key, pres, vals)
    if not s.writePatch(0, first, slots, patch, ownersLeft):
      raise newException(RepairError, "cannot write a patch window")
    ownersAdded += ownersLeft.len
    ownersLeft.clear()

# ---------------------------------------------------------------- passes

type
  Unit* = tuple[peer: string, first: int64, slots: int, digest: uint64]
  RepairState* = object
    ## What a replica remembers between passes, per peer and unit: the two
    ## digests last seen, so a unit is not asked for again until one changes.
    seen: Table[(string, int64, int), (uint64, uint64)]
    queue*: seq[Unit]
    passes*, unitsChecked*, unitsRepaired*, slotsFilled*, ownersAdded*, errors*: int
    deferred*: int      ## calls that ended for lack of time in the step: not faults, the next step goes on
    seriesAdded*: int   ## series a repaired unit had none of before
    filledKinds*: Table[string, int]   ## slots filled, by the kind of the series (the key up to its first separator)

proc filledKinds*(r: RepairState): string =
  ## For the stats line: the slots filled so far, by kind of series, as `kind:n,kind:n`; `none` before the first.
  var parts: seq[string]
  for k, n in r.filledKinds: parts.add k & ":" & $n
  parts.sort()
  result = if parts.len == 0: "none" else: parts.join(",")

proc digestOrQuarantine(s: var Store, first: int64, slots: int): uint64 =
  ## Our digest of a range; a file of it that fails a check is moved aside
  ## first (so the range is repaired from the peer).
  for _ in 0 .. 16:
    try:
      return s.localDigest(first, slots)
    except CorruptFile as e:
      s.quarantine(e.file)
  s.localDigest(first, slots)

proc seenCount*(r: RepairState): int = r.seen.len
  ## Units remembered between passes (they are forgotten when the peer stops listing them).

proc recentQueued*(r: RepairState, nowSeconds, windowSeconds: int64, step: int): int =
  ## Queued units that end within the last `windowSeconds` (see ready.nim).
  for u in r.queue:
    if (u.first + u.slots) * step > nowSeconds - windowSeconds: inc result

proc plan*(r: var RepairState, s: var Store, peer: string, get: Getter, nowSeconds: int64) =
  ## Step 1 against one peer: queues the units worth a look, newest first.
  let (oldest, _) = s.keptSpans(0, nowSeconds)
  let flushed = if s.window > 0: s.window else: nowSeconds div s.step
  let theirs = remoteUnits(get)
  # forget the units the peer does not list any more (windows merged into a
  # sealed span, spans past retention), or `seen` would grow for ever
  var listed: HashSet[(int64, int)]
  for (first, slots, d) in theirs: listed.incl (first, slots)
  var gone: seq[(string, int64, int)]
  for k in r.seen.keys:
    if k[0] == peer and (k[1], k[2]) notin listed: gone.add k
  for k in gone: r.seen.del k
  for (first, slots, d) in theirs:
    if first < oldest or first + slots > flushed: continue
    let mine = s.digestOrQuarantine(first, slots)
    if d == mine: continue
    if r.seen.getOrDefault((peer, first, slots), (0'u64, 0'u64)) == (d, mine): continue
    if r.queue.anyIt(it.peer == peer and it.first == first and it.slots == slots): continue
    r.queue.add (peer, first, slots, d)
  r.queue.sort(proc (a, b: Unit): int = cmp(b.first + b.slots, a.first + a.slots))

proc planOrDefer*(r: var RepairState, s: var Store, peer: string, get: Getter, nowSeconds: int64): bool =
  ## `plan`, but a step with no time left is not a fault: it is counted in `deferred` and the answer is
  ## false (the peer's units were not read; the next pass asks again). Any other error is raised as in `plan`.
  try:
    r.plan(s, peer, get, nowSeconds)
    result = true
  except StepOutOfTime:
    inc r.deferred

proc work*(r: var RepairState, s: var Store, u: Unit, get: Getter, nowSeconds: int64) =
  ## Steps 2 and 3 for one queued unit; a sealed span is sealed again.
  var filled, added, owned: int
  # The patches of a unit are sealed into its span once, after the last one
  # (a seal of a big span takes seconds); while the unit goes on over several
  # steps, `maintain` leaves the span alone.
  let span = spanStart(s.levels[0].spanSlots, u.first)
  s.hold.incl span
  var carryOn = false
  try:
    s.repairUnit(get, u.first, u.slots, filled, added, owned, r.filledKinds)
  except CorruptFile as e:
    s.quarantine(e.file)         # the next pass fills its range
    raise newException(RepairError, e.msg)
  except StepOutOfTime:
    carryOn = true
    raise
  finally:
    if not carryOn: s.hold.excl span
  s.meter.measure(phSeal):
    s.maintain(nowSeconds)
  inc r.unitsChecked
  if filled > 0 or owned > 0: inc r.unitsRepaired
  r.slotsFilled += filled
  r.seriesAdded += added
  r.ownersAdded += owned
  r.seen[(u.peer, u.first, u.slots)] = (u.digest, s.digestOrQuarantine(u.first, u.slots))
