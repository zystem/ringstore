## Replica repair: two stores with different gaps (and different local ids)
## repair each other, first through a direct call of the serving functions,
## then over mutual TLS through the read server. Test keys and certificates
## are made with `openssl` in a temporary directory.
## Results: build/t_repair.xml (JUnit).

import std/[atomics, os, osproc, sequtils, streams, strutils, tables, unittest, uri]
import ringstore/[http, repair, server, store, tls]

let junit = newJUnitOutputFormatter(newFileStream("build/t_repair.xml", fmWrite))
addOutputFormatter(junit)

let dirA = getTempDir() / "ringstore-t-repair-a"
let dirB = getTempDir() / "ringstore-t-repair-b"
let levels = defaultLevels(10, 0, 0)
const base = 1_000_000'i64 * 2880        # level-0 slot at the start of a level-1 span
const span0 = base
const span1 = base + 720
const endSlot = base + 2 * 720 + 60      # spans 0 and 1 sealed, span 2 open
const nowS = endSlot * 10

proc valueOf(slot: int64, shift: float64): float64 = float64(slot - base) * 0.5 + shift

proc fill(dir: string, keys: seq[string], keep: proc (key: string, slot: int64): bool,
          shift: float64) =
  ## Every key in every slot the predicate keeps, flushed per window.
  var st = newStore(dir, 30, levels)
  for slot in base ..< endSlot:
    for k in keys:
      if keep(k, slot): st.add(k, slot, valueOf(slot, shift))
    if (slot + 1) mod 30 == 0: st.flush()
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
    of "/v1/repair/spans": spanLines(dir, 0, emit)
    of "/v1/repair/presence": presenceLines(dir, 0, parseBiggestInt(q["span"]), emit)
    of "/v1/repair/fetch":
      var keys: seq[uint64]
      for h in q["keys"].split(','): keys.add fromHex[uint64](h)
      fetchLines(dir, 0, parseBiggestInt(q["span"]), keys, emit)
    else: return 404
    200

proc pass(dir: string, peer: Getter, r: var RepairState): int =
  ## One pass against one peer: plan, then every queued span. Returns the
  ## number of spans that were queued.
  var st = newStore(dir, 30, levels)
  r.plan(st, "peer", peer, nowS)
  result = r.queue.len
  while r.queue.len > 0:
    let (p, span, d) = r.queue[0]
    r.queue.delete(0)
    r.work(st, p, span, d, peer, nowS)
  check st.writeErrors == 0
  st.close()

proc setupPair() =
  ## A: k1 lacks slots 100-199 of span 0, k2 is missing, and A was down for
  ## the whole of span 1. B: k1 lacks slots 300-399 of span 0; B's values are
  ## A's + 1000, so a slot A had and B overwrote would show. Keys go in in a
  ## different order, so the local ids differ.
  removeDir(dirA)
  removeDir(dirB)
  fill(dirA, @["k1", "k3"], proc (k: string, slot: int64): bool =
    let o = slot - base
    not (k == "k1" and o in 100'i64 ..< 200) and not (o in 720'i64 ..< 1440), 0.0)
  fill(dirB, @["k3", "k2", "k1"], proc (k: string, slot: int64): bool =
    let o = slot - base
    not (k == "k1" and o in 300'i64 ..< 400), 1000.0)

proc digests(dir: string): seq[uint64] =
  var st = newStore(dir, 30, levels)
  result = @[st.localDigest(0, span0), st.localDigest(0, span1)]
  st.close()

suite "repair, direct":
  test "the presence digest does not depend on local ids or on values":
    removeDir(dirA)
    removeDir(dirB)
    let all = proc (k: string, slot: int64): bool = true
    fill(dirA, @["x", "y", "z"], all, 0.0)
    fill(dirB, @["z", "x", "y"], all, 5.0)
    let a = digests(dirA)
    check a[0] != 0 and a[1] != 0
    check a == digests(dirB)

  test "A fills its gaps from B and keeps every slot it had":
    setupPair()
    check digests(dirA)[0] != digests(dirB)[0]
    var r: RepairState
    check pass(dirA, direct(dirB), r) == 2          # spans 0 and 1, not the open span 2
    check r.spansRepaired == 2 and r.errors == 0
    check r.seriesAdded == 1                         # k2
    # k1, span 0: A's own values everywhere it had them, B's in 100-199
    let h = history(dirA, "k1").filterIt(it[0] < span1 * 10)
    check h.len == 720
    for (sec, v) in h:
      let o = sec div 10 - base
      let want = if o in 100'i64 ..< 200: valueOf(base + o, 1000.0) else: valueOf(base + o, 0.0)
      check v == want
    # span 1 (A was down) and k2 come from B whole
    check history(dirA, "k3").filterIt(it[0] >= span1 * 10 and it[0] < (span1 + 720) * 10) ==
          history(dirB, "k3").filterIt(it[0] >= span1 * 10 and it[0] < (span1 + 720) * 10)
    check history(dirA, "k2").filterIt(it[0] < (span1 + 720) * 10) ==
          history(dirB, "k2").filterIt(it[0] < (span1 + 720) * 10)
    check r.slotsFilled == 100 + 3 * 720 + 720       # k1 gap, span 1 of k1/k3/k2, k2 span 0
    # level 1 follows: slot of level-0 slots 150-152 is there, from B's values
    let l1 = history(dirA, "k1", 1, 2).filterIt(it[0] == (base + 150) * 10)
    check l1 == @[((base + 150) * 10, valueOf(base + 152, 1000.0))]
    check history(dirA, "k1", 1, 0).filterIt(it[0] < span1 * 10).len == 240

  test "after both sides repaired, digests match and a pass queues nothing":
    setupPair()
    var ra, rb: RepairState
    discard pass(dirA, direct(dirB), ra)
    discard pass(dirB, direct(dirA), rb)
    check rb.slotsFilled == 100                      # k1 300-399 of span 0
    check digests(dirA) == digests(dirB)
    check pass(dirA, direct(dirB), ra) == 0
    check pass(dirB, direct(dirA), rb) == 0
    # B kept its own values in 100-199, which A had lacked
    check history(dirB, "k1").filterIt(it[0] == (base + 150) * 10)[0][1] ==
          valueOf(base + 150, 1000.0)

  test "a span already looked at is not asked for again while both digests stay":
    setupPair()
    removeFile(dirB / "l0" / ("s-" & $span1 & ".rs"))
    var r: RepairState
    discard pass(dirA, direct(dirB), r)
    # B now lacks span 1 and A has it: nothing to take from B, nothing queued
    check pass(dirA, direct(dirB), r) == 0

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
    var st = newStore(dirA, 30, levels)
    var filled, added: int
    expect RepairError:
      st.repairSpan(liar, span0, 0, filled, added)
    check filled == 0
    st.close()

  test "a segment that cannot be read is never replaced by a patch":
    setupPair()
    let seg = dirA / "l0" / ("s-" & $span0 & ".rs")
    writeFile(seg, "broken")
    var st = newStore(dirA, 30, levels)
    var filled, added: int
    expect IOError:                                  # repair does not start
      st.repairSpan(direct(dirB), span0, 0, filled, added)
    # a patch that is there anyway is not sealed over the broken segment
    var patch = @[(st.seriesId("k1"), @[true] & newSeq[bool](719), @[1.0])]
    check st.writePatch(0, span0, 720, patch)
    st.maintain(nowS)
    check st.writeErrors >= 1
    check readFile(seg) == "broken"
    var windows = 0
    for (k, first, path) in tableFiles(dirA / "l0"):
      if k == 'w' and first == span0: inc windows
    check windows == 1                               # the patch waits
    st.close()

  test "spans past retention and the open span are not queued":
    setupPair()
    let short = @[LevelSpec(step: 10, spanSlots: 720, retentionSpans: 1),
                  LevelSpec(step: 30, spanSlots: 960, retentionSpans: 0)]
    var st = newStore(dirA, 30, short)
    var r: RepairState
    r.plan(st, "peer", direct(dirB), nowS)
    check r.queue.mapIt(it[1]) == @[span1]           # span 0 is past retention
    st.close()

# ---------------------------------------------------------------- over mTLS

let pki = getTempDir() / "ringstore-t-repair-pki"

proc sh(cmd: string) =
  let (output, code) = execCmdEx(cmd, workingDir = pki)
  doAssert code == 0, cmd & "\n" & output

proc makeCa(name: string) =
  sh "openssl ecparam -name prime256v1 -genkey -noout -out " & name & ".key"
  sh "openssl req -x509 -new -key " & name & ".key -subj /CN=" & name &
     " -days 2 -out " & name & ".pem"

proc makeCert(ca, name, san: string) =
  sh "openssl ecparam -name prime256v1 -genkey -noout -out " & name & ".key"
  sh "openssl req -new -key " & name & ".key -subj /CN=" & name & " -out " & name & ".csr"
  writeFile(pki / name & ".ext", "subjectAltName=DNS:" & san &
            "\nextendedKeyUsage=serverAuth,clientAuth\n")
  sh "openssl x509 -req -in " & name & ".csr -CA " & ca & ".pem -CAkey " & ca &
     ".key -CAcreateserial -days 2 -extfile " & name & ".ext -out " & name & ".pem"

proc pem(name: string): string = readFile(pki / name)

suite "repair, over mTLS":
  test "A repairs from B through B's read server":
    removeDir(pki)
    createDir(pki)
    makeCa("ca")
    makeCert("ca", "replica-b", "ringstore")
    makeCert("ca", "replica-a", "ringstore")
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
    check pass(dirA, overTls, r) == 2
    check r.slotsFilled == 100 + 3 * 720 + 720
    var rb: RepairState
    discard pass(dirB, direct(dirA), rb)
    check digests(dirA) == digests(dirB)
    # bad requests are answered 400, not served
    let before = served.load
    var lines: seq[string]
    let keep: LineProc = proc (l: openArray[char]) = lines.add "x"
    check overTls("/v1/repair/presence?level=1&span=" & $span0, keep) == 400
    check overTls("/v1/repair/fetch?level=0&span=" & $span0 & "&keys=zz", keep) == 400
    check served.load == before + 2
    removeDir(pki)

junit.close()
quit(if programResult == 0: 0 else: 1)
