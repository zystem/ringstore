## The log of container terminations (docs/read-api.md, `events`): why a container was restarted or a pod
## evicted, kept for a year, apart from the series. A record is one kind of termination of one container in
## one calendar hour, folded: the same pod (uid), container, reason and exit code in the same hour is one
## record with a count. So the id of a record is the same on every replica, and replicas merge their records
## by taking the larger count (a count never goes down, so a merge is safe to repeat).
##
## Files: `events/ev-YYYYMMDD.txt` in the data directory, one per UTC day of the hour of the termination
## (docs/format.md). Text lines, sorted by id, then a line `end COUNT CRC32C`: a file that does not check is
## moved aside as `.bad` and read as empty, and repair fills it from a peer. A file is rewritten whole
## (temporary file, fdatasync, rename): a day holds at most some thousands of lines. Written from the watch
## thread (podevents.nim) and from repair in the scraping loop, so every change goes through one lock; a
## reader (the server thread) takes no lock, the rename makes a file whole or absent.

import std/[algorithm, atomics, locks, os, posix, strutils, tables, times]
import store, repair

const
  ReasonNames* = ["other", "OOMKilled", "Error", "Completed", "ContainerCannotRun", "DeadlineExceeded", "Evicted"]
  KindNames* = ["terminated", "evicted"]
  QosNames* = ["", "Guaranteed", "Burstable", "BestEffort"]
  EventMagic = "ringstore-events 1"
  Fields = 19

type
  EventRec* = object
    kind*: uint8            ## index in KindNames
    reason*: uint8          ## index in ReasonNames; 0 = another reason, then `reasonText`
    qos*: uint8             ## index in QosNames; 0 = unknown
    reasonText*: string
    exitCode*: int
    ns*, pod*, uid*, container*, node*: string
    hour*: int64            ## unix hour of the termination: part of the id
    firstAt*, lastAt*: int64    ## unix seconds of the first and the last termination folded in
    count*, missed*, restartCount*: int
    workingSet*: int64      ## bytes, the last scrape before the kill; -1 = none
    memLimit*, memRequest*: int64   ## bytes of the container's memory limit and request; 0 = none

var evLock: Lock
initLock(evLock)
var evWritten*, evMerged*, evErrors*, evRelists*, evCorrupt*, evSeen*: Atomic[int]

template bump*(a: var Atomic[int], n = 1) = discard a.fetchAdd(n)

proc str(line: openArray[char]): string =
  result = newString(line.len)
  for i, c in line: result[i] = c

proc reasonId*(name: string): uint8 =
  for i in 1 ..< ReasonNames.len:
    if ReasonNames[i] == name: return uint8(i)
  0

proc reasonName*(r: EventRec): string =
  if r.reason == 0: r.reasonText else: ReasonNames[r.reason]

proc qosId*(name: string): uint8 =
  for i in 1 ..< QosNames.len:
    if QosNames[i] == name: return uint8(i)
  0

proc recId*(r: EventRec): string =
  ## What makes two records one: the same container instance family, kind, reason, exit code and hour.
  result = r.ns & "\x1f" & r.uid & "\x1f" & r.container & "\x1f" & $r.kind & "\x1f" & $r.reason
  if r.reason == 0: result.add "\x1f" & r.reasonText
  result.add "\x1f" & $r.exitCode & "\x1f" & $r.hour

proc clean(s: string): string =
  if s.len == 0: return "-"
  result = s
  for i in 0 ..< result.len:
    if result[i] < ' ' or result[i] == '\x7f': result[i] = '?'

proc unclean(s: string): string = (if s == "-": "" else: s)

proc toLine*(r: EventRec): string =
  [$r.kind, $r.reason, clean(r.reasonText), $r.exitCode, clean(r.ns), clean(r.pod), clean(r.uid),
   clean(r.container), clean(r.node), $r.hour, $r.firstAt, $r.lastAt, $r.count, $r.missed, $r.restartCount,
   $r.workingSet, $r.memLimit, $r.memRequest, $r.qos].join("\t")

proc fromLine*(line: string, r: var EventRec): bool =
  ## false for a line that is not a record.
  let f = line.split('\t')
  if f.len != Fields: return false
  try:
    let kind = parseInt(f[0])
    let reason = parseInt(f[1])
    let qos = parseInt(f[18])
    if kind < 0 or kind >= KindNames.len or reason < 0 or reason >= ReasonNames.len or
       qos < 0 or qos >= QosNames.len: return false
    r = EventRec(kind: uint8(kind), reason: uint8(reason), qos: uint8(qos), reasonText: unclean(f[2]),
                 exitCode: parseInt(f[3]), ns: unclean(f[4]), pod: unclean(f[5]), uid: unclean(f[6]),
                 container: unclean(f[7]), node: unclean(f[8]), hour: parseBiggestInt(f[9]),
                 firstAt: parseBiggestInt(f[10]), lastAt: parseBiggestInt(f[11]), count: parseInt(f[12]),
                 missed: parseInt(f[13]), restartCount: parseInt(f[14]), workingSet: parseBiggestInt(f[15]),
                 memLimit: parseBiggestInt(f[16]), memRequest: parseBiggestInt(f[17]))
    true
  except ValueError:
    false

proc merge*(a: var EventRec, b: EventRec) =
  ## b into a, both of one id. Counts only grow; the details come from the later termination.
  if b.lastAt > a.lastAt:
    a.workingSet = b.workingSet
    a.memLimit = b.memLimit
    a.memRequest = b.memRequest
    a.qos = b.qos
    a.node = b.node
  a.firstAt = min(a.firstAt, b.firstAt)
  a.lastAt = max(a.lastAt, b.lastAt)
  a.count = max(a.count, b.count)
  a.missed = max(a.missed, b.missed)
  a.restartCount = max(a.restartCount, b.restartCount)

# ---------------------------------------------------------------- files

proc dayOf*(hour: int64): int64 = hour div 24
  ## The UTC day number (days since 1970-01-01) of a unix hour.

proc dayName*(day: int64): string = fromUnix(day * 86400).utc.format("yyyyMMdd")

proc parseDay*(s: string): int64 =
  ## The day number of "YYYYMMDD"; -1 for anything else.
  if s.len != 8: return -1
  try:
    parse(s, "yyyyMMdd", utc()).toTime.toUnix div 86400
  except TimeParseError, ValueError:
    -1

proc eventsDir*(dir: string): string = dir / "events"

proc dayPath(dir: string, day: int64): string = eventsDir(dir) / ("ev-" & dayName(day) & ".txt")

proc writeAtomic(path, data: string): bool =
  let tmp = path & ".tmp"
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o644)
  if fd < 0: return false
  var off = 0
  while off < data.len:
    let n = posix.write(fd, unsafeAddr data[off], data.len - off)
    if n <= 0:
      discard posix.close(fd)
      return false
    off += n
  let ok = fdatasync(fd) == 0
  discard posix.close(fd)
  if not ok: return false
  try:
    moveFile(tmp, path)
  except OSError:
    return false
  true

proc bodyCrc(body: string): uint32 = crc32c(body.toOpenArrayByte(0, body.len - 1))

proc encodeDay*(recs: seq[EventRec]): string =
  var lines: seq[string]
  for r in recs: lines.add toLine(r)
  var order = newSeq[(string, int)](recs.len)
  for i, r in recs: order[i] = (recId(r), i)
  order.sort(proc (a, b: (string, int)): int = cmp(a[0], b[0]))
  result = EventMagic & "\n"
  for o in order: result.add lines[o[1]] & "\n"
  result.add "end " & $recs.len & " " & toHex(int64(bodyCrc(result)), 8).toLowerAscii & "\n"

proc decodeDay*(data: string, recs: var seq[EventRec]): bool =
  ## false when the file does not check (the checksum, the count, a line); `recs` is then not to be used.
  recs.setLen 0
  if data.len < 2 or data[^1] != '\n': return false
  let cut = data.rfind('\n', 0, data.len - 2) + 1
  let last = data[cut ..< data.len - 1].split(' ')
  if last.len != 3 or last[0] != "end": return false
  let body = data[0 ..< cut]
  try:
    if body.len == 0 or bodyCrc(body) != fromHex[uint32](last[2]): return false
    let want = parseInt(last[1])
    var first = true
    for line in body.splitLines:
      if line.len == 0: continue
      if first:
        if line != EventMagic: return false
        first = false
        continue
      var r: EventRec
      if not fromLine(line, r): return false
      recs.add r
    result = not first and recs.len == want
  except ValueError:
    result = false

proc loadDay(dir: string, day: int64, recs: var seq[EventRec]): bool =
  ## A missing file is an empty day (true); a file that does not check is moved aside and is an empty day
  ## too (false).
  let path = dayPath(dir, day)
  recs.setLen 0
  if not fileExists(path): return true
  var data = ""
  try:
    data = readFile(path)
  except IOError:
    bump(evErrors)
    return false
  if decodeDay(data, recs): return true
  recs.setLen 0
  bump(evCorrupt)
  stderr.writeLine "events: ", path, " does not check: moved aside as .bad"
  try:
    moveFile(path, path & ".bad")
  except OSError:
    bump(evErrors)
    stderr.writeLine "events: ", path, " could not be moved aside: ", getCurrentExceptionMsg()
  false

proc dayFiles(dir: string): seq[int64] =
  ## The days that have a file, ascending.
  if not dirExists(eventsDir(dir)): return
  for f in walkFiles(eventsDir(dir) / "ev-*.txt"):
    let name = extractFilename(f)
    let day = parseDay(name[3 ..< name.len - 4])
    if day >= 0: result.add day
  result.sort

proc addRecords*(dir: string, recs: openArray[EventRec]): int =
  ## Puts the records into their day files, merged by id. Returns how many were new or changed.
  if recs.len == 0: return 0
  var byDay = initTable[int64, seq[EventRec]]()
  for r in recs: byDay.mgetOrPut(dayOf(r.hour), @[]).add r
  {.cast(gcsafe).}:
    withLock evLock:
      createDir(eventsDir(dir))
      for day, list in byDay:
        var have: seq[EventRec]
        discard loadDay(dir, day, have)
        var index = initTable[string, int]()
        for i, r in have: index[recId(r)] = i
        var changed = 0
        for r in list:
          let id = recId(r)
          if id in index:
            var m = have[index[id]]
            merge(m, r)
            if toLine(m) != toLine(have[index[id]]):
              have[index[id]] = m
              inc changed
          else:
            index[id] = have.len
            have.add r
            inc changed
        if changed > 0:
          if writeAtomic(dayPath(dir, day), encodeDay(have)):
            result += changed
            bump(evWritten, changed)
          else:
            bump(evErrors)

proc queryEvents*(dir: string, fromS, toS: int64, kind: int, reason, ns: string): seq[EventRec] =
  ## The records whose time overlaps [fromS, toS], oldest first. kind < 0 = any; empty reason or ns = any.
  let firstDay = max(fromS, 0) div 86400 - 1     # a record folds an hour: its first termination can be a day earlier
  let lastDay = toS div 86400 + 1
  for day in dayFiles(dir):
    if day < firstDay or day > lastDay: continue
    var recs: seq[EventRec]
    {.cast(gcsafe).}:
      withLock evLock:
        discard loadDay(dir, day, recs)
    for r in recs:
      if r.lastAt < fromS or r.firstAt > toS: continue
      if kind >= 0 and int(r.kind) != kind: continue
      if reason.len > 0 and reasonName(r) != reason: continue
      if ns.len > 0 and r.ns != ns: continue
      result.add r
  result.sort(proc (a, b: EventRec): int =
    result = cmp(a.lastAt, b.lastAt)
    if result == 0: result = cmp(recId(a), recId(b)))

proc pruneEvents*(dir: string, nowS: int64, retentionS: int) =
  ## Deletes the day files that end before the retention.
  if retentionS <= 0: return
  let limit = (nowS - retentionS) div 86400
  {.cast(gcsafe).}:
    withLock evLock:
      for day in dayFiles(dir):
        if day < limit:
          try:
            removeFile(dayPath(dir, day))
          except OSError:
            bump(evErrors)

proc loadTracker*(dir: string): Table[string, int] =
  ## The largest restart count seen for each container of each pod (uid and name), from the records:
  ## what a restarted process knows of what it recorded before.
  for day in dayFiles(dir):
    var recs: seq[EventRec]
    {.cast(gcsafe).}:
      withLock evLock:
        discard loadDay(dir, day, recs)
    for r in recs:
      if r.kind == 0:
        let k = r.uid & "\x1f" & r.container
        result[k] = max(result.getOrDefault(k, 0), r.restartCount)

# ---------------------------------------------------------------- replicas

proc dayDigest(dir: string, day: int64): string =
  var data = ""
  try:
    data = readFile(dayPath(dir, day))
  except IOError:
    return ""
  var recs: seq[EventRec]
  if not decodeDay(data, recs): return ""
  data[data.rfind(' ', 0, data.len - 2) + 1 ..< data.len - 1]

proc eventDaysLines*(dir: string, emit: EmitProc) =
  ## "YYYYMMDD<TAB>digest" for every day that has a file: what a peer compares.
  for day in dayFiles(dir):
    let d = dayDigest(dir, day)
    if d.len > 0: emit dayName(day) & "\t" & d

proc eventDayLines*(dir: string, day: int64, emit: EmitProc) =
  var recs: seq[EventRec]
  {.cast(gcsafe).}:
    withLock evLock:
      discard loadDay(dir, day, recs)
  for r in recs: emit toLine(r)

proc repairEvents*(dir: string, get: Getter, nowS: int64, retentionS: int): int =
  ## Takes from a peer the days that differ from ours and merges them. Returns the records that were new or
  ## changed here. A peer without events (404, an older version) is left alone.
  var theirs: seq[(int64, string)]
  let status = get("/v1/events/days", proc (line: openArray[char]) =
    let f = str(line).split('\t')
    if f.len == 2:
      let day = parseDay(f[0])
      if day >= 0: theirs.add (day, f[1]))
  if status != 200: return 0
  let limit = if retentionS > 0: (nowS - retentionS) div 86400 else: 0'i64
  for (day, digest) in theirs:
    if day < limit or dayDigest(dir, day) == digest: continue
    var incoming: seq[EventRec]
    let s2 = get("/v1/events/day?day=" & dayName(day), proc (line: openArray[char]) =
      var r: EventRec
      if fromLine(str(line), r): incoming.add r)
    if s2 == 200: result += addRecords(dir, incoming)
  if result > 0: bump(evMerged, result)

# ---------------------------------------------------------------- memory before a kill

const MemRing = 6
type MemHist = object
  at: array[MemRing, int64]
  bytes: array[MemRing, int64]
  n: int

var memTable: Table[string, MemHist]

proc noteMem*(key: string, atS: int64, bytes: int64) =
  ## The working set of a container at a time (the kubelet's own timestamp), the last few kept: the value
  ## before a kill is what a termination record carries.
  {.cast(gcsafe).}:
    withLock evLock:
      var h = memTable.getOrDefault(key)
      let newest = (h.n + MemRing - 1) mod MemRing
      if h.n > 0 and h.at[newest] == atS: return
      h.at[h.n mod MemRing] = atS
      h.bytes[h.n mod MemRing] = bytes
      inc h.n
      if h.n >= 2 * MemRing: h.n = h.n - MemRing      # keeps the order of the ring, only the count wraps
      memTable[key] = h

proc memBefore*(key: string, atS: int64): int64 =
  ## The latest working set at or before the time; -1 when there is none.
  result = -1
  var best = low(int64)
  {.cast(gcsafe).}:
    withLock evLock:
      if key notin memTable: return
      let h = memTable[key]
      for i in 0 ..< min(h.n, MemRing):
        if h.at[i] <= atS and h.at[i] > best:
          best = h.at[i]
          result = h.bytes[i]

proc sweepMem*(nowS, keepS: int64) =
  ## Forgets the containers not seen for `keepS` seconds.
  {.cast(gcsafe).}:
    withLock evLock:
      var gone: seq[string]
      for k, h in memTable:
        var newest = low(int64)
        for i in 0 ..< min(h.n, MemRing): newest = max(newest, h.at[i])
        if newest < nowS - keepS: gone.add k
      for k in gone: memTable.del k
