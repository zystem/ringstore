## Replica repair: two stores with different gaps repair each other, sealed spans and windows of the open span, slots and
## owners of pods; first through a direct call of the serving functions,
## then over mutual TLS through the read server. Test keys and certificates
## are made with `openssl` in a temporary directory (testpki.nim).
## Results: build/t_repair.xml (JUnit).

import std/[atomics, os, sequtils, sets, streams, strutils, tables, unittest, uri]
import ringstore/[http, lanes, owners, repair, server, store, tls]
import testpki

let junit = newJUnitOutputFormatter(newFileStream("build/t_repair.xml", fmWrite))
addOutputFormatter(junit)

let dirA = getTempDir() / "ringstore-t-repair-a"
let dirB = getTempDir() / "ringstore-t-repair-b"
let levels = defaultLevels(10, 0, 0)
const base = 1_000_000'i64 * 2880        # level-0 slot at the start of a level-1 span
const span0 = base
const span1 = base + 720
const span2 = base + 1440                # the open span
const endSlot = base + 2 * 720 + 60      # spans 0 and 1 sealed, 10 windows of span 2
const nowS = endSlot * 10
const ws = 6                             # window slots: 1 minute

proc key(pod: string): string = "pmem\x1fn1\x1fns\x1f" & pod & "\x1f"
proc valueOf(slot: int64, shift: float64): float64 = float64(slot - base) * 0.5 + shift

proc fill(dir: string, pods: seq[string], keep: proc (pod: string, o: int64): bool,
          shift: float64, owned = true, windowSlots = ws) =
  ## Every pod in every slot the predicate keeps, flushed per window; owners
  ## known (Deployment web) when `owned`.
  var st = newStore(dir, windowSlots, levels)
  if owned:
    st.setOwners(pods.mapIt(("ns", it, (kind: "Deployment", name: "web"))))
  for slot in base ..< endSlot:
    for p in pods:
      if keep(p, slot - base): st.add(key(p), slot, valueOf(slot, shift))
    if (slot + 1) mod windowSlots == 0: st.flush()
  check st.writeErrors == 0
  st.close()

proc direct(dir: string): Getter =
  ## A peer whose data directory is `dir`, called without a network.
  result = proc (path: string, onLine: LineProc): int =
    let u = parseUri(path)
    var q = initTable[string, string]()
    for k, v in decodeQuery(u.query): q[k] = v
    let emit: EmitProc = proc (line: string) {.gcsafe.} =
      {.cast(gcsafe).}: onLine(line.toOpenArray(0, line.len - 1))
    case u.path
    of "/v1/repair/units": unitLines(dir, 0, emit)
    of "/v1/repair/presence":
      presenceLines(dir, 0, parseBiggestInt(q["first"]), parseInt(q["slots"]), emit)
    of "/v1/repair/fetch":
      var keys: seq[uint64]
      for h in q["keys"].split(','): keys.add fromHex[uint64](h)
      fetchLines(dir, 0, parseBiggestInt(q["first"]), parseInt(q["slots"]), keys, emit)
    else: return 404
    200

proc pass(dir: string, peer: Getter, r: var RepairState, windowSlots = ws): int =
  ## One pass against one peer: plan, then every queued unit. Returns the
  ## number of units that were queued.
  var st = newStore(dir, windowSlots, levels)
  r.plan(st, "peer", peer, nowS)
  result = r.queue.len
  while r.queue.len > 0:
    let u = r.queue[0]
    r.queue.delete(0)
    r.work(st, u, peer, nowS)
  check st.writeErrors == 0
  st.close()

proc setupPair(windowSlotsB = ws) =
  ## A: k1 lacks slots 100-199 of span 0 and 1450-1459 of the open span, k2
  ## is missing, A was down for the whole of span 1, and A never listed
  ## owners. B: k1 lacks slots 300-399 of span 0; B's values are A's + 1000,
  ## so a slot A had and B overwrote would show. Pods go in in a different
  ## order.
  removeDir(dirA)
  removeDir(dirB)
  fill(dirA, @["k1", "k3"], proc (p: string, o: int64): bool =
    not (p == "k1" and (o in 100'i64 ..< 200 or o in 1450'i64 ..< 1460)) and
      not (o in 720'i64 ..< 1440), 0.0, owned = false)
  fill(dirB, @["k3", "k2", "k1"], proc (p: string, o: int64): bool =
    not (p == "k1" and o in 300'i64 ..< 400), 1000.0, windowSlots = windowSlotsB)

proc allUnits(dir: string): seq[(int64, int)] = units(dir, 0)

proc digests(dir: string, us: seq[(int64, int)]): seq[uint64] =
  var st = newStore(dir, ws, levels)
  for (f, n) in us: result.add st.localDigest(f, n)
  st.close()

proc lanesOf(dir: string): seq[string] =
  var res: seq[string]
  workloadLines(dir, "ns", "Deployment", "web",
    LaneQuery(metric: "pmem", fromS: low(int64), toS: high(int64), grace: 600),
    proc (l: string) {.gcsafe.} =
      {.cast(gcsafe).}:
        if l.startsWith("lane ") or l.startsWith("piece "): res.add l)
  res                     # the layout only: values differ between replicas

suite "repair, direct":
  test "the digest does not depend on the order series came in or on values":
    removeDir(dirA)
    removeDir(dirB)
    let all = proc (p: string, o: int64): bool = true
    fill(dirA, @["x", "y", "z"], all, 0.0)
    fill(dirB, @["z", "x", "y"], all, 5.0)
    let us = allUnits(dirA)
    check us.len == 2 + 10                         # 2 sealed spans, 10 windows
    check us == allUnits(dirB)
    let a = digests(dirA, us)
    check a.allIt(it != 0)
    check a == digests(dirB, us)

  test "a window file records the digest a merge of its range gives":
    removeDir(dirA)
    fill(dirA, @["x", "y"], proc (p: string, o: int64): bool = o mod 5 != 1, 0.0)
    var st = newStore(dirA, ws, levels)
    var t = openTable(toSeq(walkFiles(dirA / "l0" / "w-*.rw"))[0])
    let recorded = t.digest
    let (f, n) = (t.first, t.slots)
    t.close()
    # a second file of the same window makes the digest be computed
    var none: seq[(string, seq[bool], seq[float64])]
    var ot: OwnerTable
    ot[podKey("ns", "x")] = (kind: "Deployment", name: "web")
    check st.writePatch(0, f, n, none, ot)          # the same owner again
    check st.localDigest(f, n) == recorded
    st.close()

  test "A fills its gaps from B, spans and windows, and keeps every slot it had":
    setupPair()
    var r: RepairState
    check pass(dirA, direct(dirB), r) > 0
    # series a unit had none of: k2 in all 12 units, k1 and k3 in span 1,
    # k1 in the window 1452-1457 (inside its gap 1450-1459)
    check r.errors == 0
    check r.seriesAdded == 12 + 2 + 1
    let h = history(dirA, key("k1"))
    check h.len == 1500
    for (sec, v) in h:
      let o = sec div 10 - base
      let fromB = o in 100'i64 ..< 200 or o in 720'i64 ..< 1440 or o in 1450'i64 ..< 1460
      check v == valueOf(base + o, if fromB: 1000.0 else: 0.0)
    check history(dirA, key("k2")) == history(dirB, key("k2"))
    check history(dirA, key("k3")).len == 1500
    # k1 gap of span 0, span 1 of k1 and k3, k2 whole, k1 gap of the open span
    check r.slotsFilled == 100 + 2 * 720 + 1500 + 10
    check r.filledKinds["pmem"] == r.slotsFilled   # by kind: every key of this test is a pmem one
    check filledKinds(r) == "pmem:" & $r.slotsFilled
    check filledKinds(RepairState()) == "none"
    # level 1 follows: the slot of level-0 slots 150-152 is there, from B
    check history(dirA, key("k1"), 1, 2).filterIt(it[0] == (base + 150) * 10) ==
          @[((base + 150) * 10, valueOf(base + 152, 1000.0))]

  test "owners come with the units, so both replicas stitch the same lanes":
    setupPair()
    check lanesOf(dirA).len == 0                   # A never listed owners
    var r: RepairState
    discard pass(dirA, direct(dirB), r)
    check r.ownersAdded > 0
    check ownersIn(dirA, 0, low(int64), high(int64)).len == 3
    check ownersIn(dirA, 1, low(int64), high(int64)).len == 3   # carried up
    var rb: RepairState
    discard pass(dirB, direct(dirA), rb)
    check lanesOf(dirA) == lanesOf(dirB)
    check lanesOf(dirA).filterIt(it.startsWith("lane ")).len == 3

  test "after both sides repaired, digests match and a pass queues nothing":
    setupPair()
    var ra, rb: RepairState
    discard pass(dirA, direct(dirB), ra)
    discard pass(dirB, direct(dirA), rb)
    check rb.slotsFilled == 100                    # k1 300-399 of span 0
    let us = allUnits(dirB)
    check digests(dirA, us) == digests(dirB, us)
    check pass(dirA, direct(dirB), ra) == 0
    check pass(dirB, direct(dirA), rb) == 0
    check history(dirB, key("k1")).filterIt(it[0] == (base + 150) * 10)[0][1] ==
          valueOf(base + 150, 1000.0)               # B kept its own value

  test "replicas with different window sizes still converge":
    setupPair(windowSlotsB = 30)
    var ra, rb: RepairState
    discard pass(dirA, direct(dirB), ra)
    discard pass(dirB, direct(dirA), rb, windowSlots = 30)
    check history(dirA, key("k1")).len == 1500
    check history(dirB, key("k1")).len == 1500
    check pass(dirA, direct(dirB), ra) == 0

  test "a unit already looked at is not asked for again while both digests stay":
    setupPair()
    removeFile(dirB / "l0" / ("s-" & $span1 & ".rs"))
    var r: RepairState
    discard pass(dirA, direct(dirB), r)
    # B lacks span 1 and A does not: nothing to take there; the rest is equal
    check pass(dirA, direct(dirB), r) == 0

  test "units a peer no longer lists are forgotten, those of other peers are kept":
    setupPair()
    var r: RepairState
    discard pass(dirA, direct(dirB), r)
    check r.seenCount > 0
    let remembered = r.seenCount
    let silent: Getter = proc (path: string, onLine: LineProc): int =
      200                                        # a peer with no units at all
    var st = newStore(dirA, ws, levels)
    r.plan(st, "other", silent, nowS)
    check r.seenCount == remembered              # "peer"'s entries are not "other"'s
    r.plan(st, "peer", silent, nowS)
    check r.seenCount == 0
    st.close()

  test "a peer that sends a key that does not match its hash is refused":
    setupPair()
    let honest = direct(dirB)
    let liar: Getter = proc (path: string, onLine: LineProc): int =
      if path.startsWith("/v1/repair/fetch"):
        let wrap: LineProc = proc (l: openArray[char]) =
          var s = newString(l.len)
          for i, ch in l: s[i] = ch
          let f = s.rsplit(' ', 1)
          let forged = f[0] & " other\tkey"
          onLine(forged.toOpenArray(0, forged.len - 1))
        return honest(path, wrap)
      honest(path, onLine)
    var st = newStore(dirA, ws, levels)
    var filled, added, owned: int
    var kinds: Table[string, int]
    expect RepairError:
      st.repairUnit(liar, span0, 720, filled, added, owned, kinds)
    check filled == 0
    st.close()

  test "a unit that does not fit in a step is sealed once, after its last patch":
    let pods = toSeq(1 .. 430).mapIt("p" & $it)       # 2 fetch requests of FetchBatch = 400
    removeDir(dirA)
    removeDir(dirB)
    fill(dirA, pods, proc (pod: string, o: int64): bool = o < 100 or o >= 200, 0.0, owned = false)
    fill(dirB, pods, proc (pod: string, o: int64): bool = true, 1000.0, owned = false)
    let honest = direct(dirB)
    var fetches = 0
    let tight: Getter = proc (path: string, onLine: LineProc): int =
      if path.startsWith("/v1/repair/fetch"):
        inc fetches
        if fetches == 2: raise newException(StepOutOfTime, "no time left in this step")
      honest(path, onLine)
    var st = newStore(dirA, ws, levels)
    var r: RepairState
    let u: Unit = ("peer", span0, 720, 0'u64)
    let sealedBefore = st.sealedSpans
    expect StepOutOfTime:
      r.work(st, u, tight, nowS)
    check span0 in st.hold
    st.maintain(nowS)                                 # a flush in between
    check st.sealedSpans == sealedBefore              # the patch of the first batch waits
    check toSeq(walkFiles(dirA / "l0" / ("w-" & $span0 & "-*.rw"))).len == 1
    r.work(st, u, honest, nowS)                       # the next step: the rest
    check span0 notin st.hold
    check st.sealedSpans == sealedBefore + 1          # sealed once
    check toSeq(walkFiles(dirA / "l0" / ("w-" & $span0 & "-*.rw"))).len == 0
    check st.writeErrors == 0
    st.close()
    for p in [pods[0], pods[399], pods[400], pods[429]]:
      check history(dirA, key(p), fromS = span0 * 10, toS = (span1 - 1) * 10).len == 720

  test "a step with no time left is deferred, not a fault; another error is still one":
    removeDir(dirA); removeDir(dirB)
    let pods = @["p1", "p2"]
    fill(dirA, pods, proc (pod: string, o: int64): bool = o < 100, 0.0, owned = false)
    fill(dirB, pods, proc (pod: string, o: int64): bool = true, 1000.0, owned = false)
    var st = newStore(dirA, ws, levels)
    var r: RepairState
    let outOfTime: Getter = proc (path: string, onLine: LineProc): int =
      raise newException(StepOutOfTime, "no time left in this step")
    check not r.planOrDefer(st, "peer", outOfTime, nowS)
    check r.deferred == 1 and r.errors == 0 and r.queue.len == 0
    check r.planOrDefer(st, "peer", direct(dirB), nowS)       # the next pass reads the units
    check r.deferred == 1 and r.queue.len > 0
    let broken: Getter = proc (path: string, onLine: LineProc): int =
      raise newException(RepairError, "the peer answered nonsense")
    expect RepairError:
      discard r.planOrDefer(st, "peer", broken, nowS)
    check r.deferred == 1                                       # a real fault is not a deferral
    st.close()

  test "a fetch reads only the series asked for":
    setupPair()
    var all: seq[string]
    presenceLines(dirB, 0, span0, 720, proc (l: string) {.gcsafe.} =
      {.cast(gcsafe).}: (if not l.startsWith("owner"): all.add l.split(' ')[0]))
    check all.len == 3
    var got: seq[string]
    fetchLines(dirB, 0, span0, 720, [fromHex[uint64](all[1])], proc (l: string) {.gcsafe.} =
      {.cast(gcsafe).}: got.add l)
    check got.len == 1 and got[0].startsWith(all[1] & " ")
    got.setLen 0
    fetchLines(dirB, 0, span0, 720, [1'u64, 2'u64], proc (l: string) {.gcsafe.} =
      {.cast(gcsafe).}: got.add l)
    check got.len == 0

  test "a fetch of FetchBatch series fits in the header limit of the server":
    let q = "GET /v1/repair/fetch?level=0&first=9223372036854775807&slots=1024&keys=" &
            toSeq(1 .. FetchBatch).mapIt(hex16(uint64(it))).join(",") &
            " HTTP/1.1\r\nHost: ringstore\r\nAccept: text/plain\r\nConnection: close\r\n\r\n"
    check q.len < 8192 - 512                  # MaxHeader of server.nim, with room to spare

  test "a segment that cannot be read is never replaced by a patch":
    setupPair()
    let seg = dirA / "l0" / ("s-" & $span0 & ".rs")
    removeFile(seg)
    createSymlink(seg.extractFilename, seg)          # a loop: open fails, ELOOP
    var st = newStore(dirA, ws, levels)
    var patch = @[(key("k1"), @[true] & newSeq[bool](719), @[1.0])]
    check st.writePatch(0, span0, 720, patch)
    st.maintain(nowS)
    check st.writeErrors >= 1 and st.corruptFiles == 0
    check symlinkExists(seg) and expandSymlink(seg) == seg.extractFilename
    check toSeq(walkFiles(dirA / "l0" / ("w-" & $span0 & "-*.rw"))).len == 1   # waits
    st.close()

  test "a corrupt segment is moved aside and filled again from the peer":
    setupPair()
    let seg = dirA / "l0" / ("s-" & $span0 & ".rs")
    writeFile(seg, "broken")
    var r: RepairState
    var st = newStore(dirA, ws, levels)
    r.plan(st, "peer", direct(dirB), nowS)
    check st.corruptFiles == 1 and fileExists(seg & ".bad")
    while r.queue.len > 0:
      let u = r.queue[0]
      r.queue.delete(0)
      r.work(st, u, direct(dirB), nowS)
    check st.writeErrors == 0
    st.close()
    # span 0 now holds what B has: k1 without 300-399, k2 and k3 whole
    let h = history(dirA, key("k1"), fromS = span0 * 10, toS = (span1 - 1) * 10)
    check h.len == 620
    check h.allIt(it[1] == valueOf(it[0] div 10, 1000.0))
    check history(dirA, key("k3"), fromS = span0 * 10, toS = (span1 - 1) * 10).len == 720
    var why = ""
    var bytes = 0'i64
    check verifyTable(seg, why, bytes) == vOk

  test "units past retention or not flushed here are not queued":
    setupPair()
    let short = @[LevelSpec(step: 10, spanSlots: 720, retentionSpans: 1),
                  LevelSpec(step: 30, spanSlots: 960, retentionSpans: 0)]
    var st = newStore(dirA, ws, short)
    var r: RepairState
    r.plan(st, "peer", direct(dirB), (endSlot - 12) * 10)   # two windows not flushed
    check r.queue.allIt(it.first >= span1)                 # span 0 is past retention
    check r.queue.allIt(it.first + it.slots <= endSlot - 12)
    check r.queue.anyIt(it.first == span1 and it.slots == 720)
    check r.queue.anyIt(it.first == span2 + 6 and it.slots == ws)   # k1 1450-1459
    check r.queue[0].first >= r.queue[^1].first             # newest first
    st.close()

# ---------------------------------------------------------------- over mTLS

let pki = getTempDir() / "ringstore-t-repair-pki"

proc pem(name: string): string = readFile(pki / name)

suite "repair, over mTLS":
  test "A repairs from B through B's read server":
    removeDir(pki)
    createDir(pki)
    makeCa(pki, "ca")
    makeCert(pki, "ca", "replica-b", "ringstore")
    makeCert(pki, "ca", "replica-a", "ringstore")
    setupPair()
    var th: Thread[ServerArgs]
    createThread(th, serve, ServerArgs(dir: dirB, caPem: pem("ca.pem"),
                                       certPem: pem("replica-b.pem"),
                                       keyPem: pem("replica-b.key"), port: 0))
    while boundPort.load == 0: sleep(10)
    var pc = HttpClient(host: "127.0.0.1", port: boundPort.load, serverName: "ringstore")
    pc.tls = newTlsClient(pem("ca.pem"), pem("replica-a.pem"), pem("replica-a.key"))
    let overTls: Getter = proc (path: string, onLine: LineProc): int =
      pc.tls.close()
      pc.get(path, "text/plain", onLine, maxLine = 256 * 1024)
    var r: RepairState
    check pass(dirA, overTls, r) > 0
    check r.errors == 0
    check r.slotsFilled == 100 + 2 * 720 + 1500 + 10
    var rb: RepairState
    discard pass(dirB, direct(dirA), rb)
    let us = allUnits(dirB)
    check digests(dirA, us) == digests(dirB, us)
    check lanesOf(dirA) == lanesOf(dirB)
    # bad requests are answered 400, not served
    let before = served.load
    let keep: LineProc = proc (l: openArray[char]) = discard
    check overTls("/v1/repair/presence?level=1&first=" & $span0 & "&slots=720", keep) == 400
    check overTls("/v1/repair/presence?level=0&first=" & $span0 & "&slots=0", keep) == 400
    check overTls("/v1/repair/fetch?level=0&first=" & $span0 & "&slots=720&keys=zz", keep) == 400
    check served.load == before + 3
    removeDir(pki)

junit.close()
quit(if programResult == 0: 0 else: 1)
