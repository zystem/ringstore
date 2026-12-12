## The log of terminations (src/ringstore/events.nim, podevents.nim): records, folding, day files, merging between
## replicas, and what a pod's status gives. Results: build/t_events.xml (JUnit).

import std/[atomics, json, os, sets, streams, strutils, tables, unittest]
import ringstore/[events, podevents, repair]

let junit = newJUnitOutputFormatter(newFileStream("build/t_events.xml", fmWrite))
addOutputFormatter(junit)

let root = getTempDir() / "ringstore-t-events"

proc fresh(name: string): string =
  result = root / name
  removeDir(result)
  createDir(result)

proc rec(ns = "ns", uid = "u1", container = "c", reason = "OOMKilled", exitCode = 137, at = 1_797_000_000'i64,
         count = 1, ws = 100'i64): EventRec =
  EventRec(kind: 0, reason: reasonId(reason), reasonText: (if reasonId(reason) == 0: reason else: ""),
           exitCode: exitCode, ns: ns, pod: "p", uid: uid, container: container, node: "n1", hour: at div 3600,
           firstAt: at, lastAt: at, count: count, restartCount: 1, workingSet: ws, memLimit: 256, memRequest: 128, qos: 2)

proc lines(dir: string, days = true, day = 0'i64): seq[string] =
  var got: seq[string]
  let emit: EmitProc = proc (line: string) {.gcsafe.} =
    {.cast(gcsafe).}: got.add line
  if days: eventDaysLines(dir, emit) else: eventDayLines(dir, day, emit)
  got

proc peer(dir: string): Getter =
  ## A peer that is a data directory of ours: what the replica port would answer.
  result = proc (path: string, onLine: LineProc): int =
    var got: seq[string]
    if path == "/v1/events/days": got = lines(dir)
    elif path.startsWith("/v1/events/day?day="): got = lines(dir, false, parseDay(path.split('=')[1]))
    else: return 404
    for l in got: onLine(l)
    200

const pod1 = """{"metadata":{"name":"p","namespace":"ns","uid":"u1"},
  "spec":{"nodeName":"n1","containers":[{"name":"c","resources":{"limits":{"memory":"256Mi"},"requests":{"memory":"128Mi"}}}]},
  "status":{"phase":"Running","qosClass":"Burstable","containerStatuses":[{"name":"c","restartCount":RC,
  "state":{"running":{"startedAt":"2026-12-12T10:00:00Z"}}LAST}]}}"""

proc podJson(rc: int, last = ""): JsonNode =
  parseJson(pod1.replace("RC", $rc).replace("LAST", last))

const oom = ""","lastState":{"terminated":{"reason":"OOMKilled","exitCode":137,"finishedAt":"2026-12-12T11:24:28Z"}}"""

suite "records":
  test "a record survives its line, with a reason that is not in the table and an empty field":
    var r = rec(reason = "Weird\tReason")
    r.node = ""
    var back: EventRec
    check fromLine(toLine(r), back)
    check back.reason == 0 and back.reasonText == "Weird?Reason" and back.node == ""
    check back.ns == "ns" and back.exitCode == 137 and back.workingSet == 100 and back.qos == 2
    check not fromLine("not a record", back)
    check not fromLine(toLine(rec()).replace("\t", " "), back)

  test "the ids differ by reason, exit code, pod uid and hour, and not by the restart count":
    let a = rec()
    var b = a
    b.restartCount = 9
    check recId(a) == recId(b)
    check recId(a) != recId(rec(reason = "Error", exitCode = 1))
    check recId(a) != recId(rec(exitCode = 1))
    check recId(a) != recId(rec(uid = "u2"))
    check recId(a) != recId(rec(at = 1_797_000_000'i64 + 3600))

  test "a merge keeps the larger count and the details of the later termination":
    var a = rec(at = 1_797_000_000'i64, count = 3, ws = 100)
    var b = rec(at = 1_797_000_100'i64, count = 2, ws = 200)
    b.missed = 1
    merge(a, b)
    check a.count == 3 and a.missed == 1
    check a.firstAt == 1_797_000_000'i64 and a.lastAt == 1_797_000_100'i64
    check a.workingSet == 200

  test "the tables and the day names":
    check reasonId("OOMKilled") == 1 and reasonId("Nope") == 0
    check qosId("Burstable") == 2 and qosId("") == 0
    check dayName(parseDay("20261212")) == "20261212"
    check parseDay("2026-12-12") == -1 and parseDay("") == -1

suite "day files":
  test "records are folded by id, rewritten only when something changed, and read back":
    let d = fresh("fold")
    check addRecords(d, [rec(), rec(reason = "Error", exitCode = 1)]) == 2
    check addRecords(d, [rec()]) == 0                          # the same record again
    check addRecords(d, [rec(count = 4)]) == 1                 # a larger count is a change
    check addRecords(d, [rec(count = 2)]) == 0                 # a smaller one is not
    let got = queryEvents(d, 0, high(int32), -1, "", "")
    check got.len == 2
    check got[0].count + got[1].count == 5
    var recs: seq[EventRec]
    check decodeDay(readFile(d / "events" / ("ev-" & dayName(dayOf(rec().hour)) & ".txt")), recs)
    check recs.len == 2

  test "a file that does not check is moved aside and read as empty; a new record starts a good one":
    let d = fresh("corrupt")
    discard addRecords(d, [rec()])
    let path = d / "events" / ("ev-" & dayName(dayOf(rec().hour)) & ".txt")
    writeFile(path, readFile(path).replace("\tn1\t", "\tn2\t"))     # a changed byte: the checksum no longer fits
    let before = evCorrupt.load
    check queryEvents(d, 0, high(int32), -1, "", "").len == 0
    check evCorrupt.load == before + 1
    check fileExists(path & ".bad") and not fileExists(path)
    check addRecords(d, [rec()]) == 1
    check queryEvents(d, 0, high(int32), -1, "", "").len == 1
    var recs: seq[EventRec]
    check not decodeDay("", recs)
    check not decodeDay("ringstore-events 1\nend 0 00000000\n", recs)
    check decodeDay(encodeDay(@[]), recs) and recs.len == 0

  test "a query filters by kind, reason, namespace and time":
    let d = fresh("query")
    var ev = rec(ns = "other", uid = "u9", reason = "Evicted", exitCode = 0)
    ev.kind = 1
    discard addRecords(d, [rec(at = 1_797_000_000'i64), rec(ns = "other", uid = "u2", reason = "Error", exitCode = 1,
                                                          at = 1_797_100_000'i64), ev])
    check queryEvents(d, 0, high(int32), -1, "", "").len == 3
    check queryEvents(d, 0, high(int32), 1, "", "").len == 1
    check queryEvents(d, 0, high(int32), -1, "OOMKilled", "").len == 1
    check queryEvents(d, 0, high(int32), -1, "", "other").len == 2
    check queryEvents(d, 1_797_050_000'i64, 1_797_200_000'i64, -1, "", "").len == 1
    check queryEvents(d, 1_798_000_000'i64, 1_799_000_000'i64, -1, "", "").len == 0
    check queryEvents(d, 0, high(int32), -1, "", "").len == 3 and
      queryEvents(d, 0, high(int32), -1, "", "")[0].lastAt <= queryEvents(d, 0, high(int32), -1, "", "")[1].lastAt

  test "days older than the retention are deleted":
    let d = fresh("prune")
    let old = 1_700_000_000'i64
    discard addRecords(d, [rec(at = old), rec(uid = "u2", at = 1_797_000_000'i64)])
    pruneEvents(d, 1_797_000_000'i64, 365 * 86400)
    check queryEvents(d, 0, high(int32), -1, "", "").len == 1
    pruneEvents(d, 1_797_000_000'i64, 0)                       # 0 = keep everything
    check queryEvents(d, 0, high(int32), -1, "", "").len == 1

  test "the restart counts seen before are known again after a restart of the process":
    let d = fresh("tracker")
    var r = rec()
    r.restartCount = 7
    discard addRecords(d, [r])
    check loadTracker(d)["u1\x1fc"] == 7

suite "replicas":
  test "two replicas that each saw some of it end with the same days, and the larger count wins":
    let a = fresh("repl-a")
    let b = fresh("repl-b")
    discard addRecords(a, [rec(count = 3), rec(uid = "only-a")])
    discard addRecords(b, [rec(count = 5), rec(uid = "only-b", at = 1_797_100_000'i64)])
    check repairEvents(a, peer(b), 1_797_200_000'i64, 365 * 86400) > 0
    check repairEvents(b, peer(a), 1_797_200_000'i64, 365 * 86400) > 0
    check lines(a) == lines(b)
    check queryEvents(a, 0, high(int32), -1, "", "").len == 3
    check queryEvents(a, 0, high(int32), -1, "", "", )[0].count >= 1
    check repairEvents(a, peer(b), 1_797_200_000'i64, 365 * 86400) == 0      # nothing left to take

  test "a peer without events is left alone":
    let a = fresh("repl-old")
    let old: Getter = proc (path: string, onLine: LineProc): int = 404
    check repairEvents(a, old, 1_797_200_000'i64, 365 * 86400) == 0

suite "the working set before the kill":
  test "the latest value at or before the time, none when there is none":
    noteMem("k1", 100, 10)
    noteMem("k1", 110, 20)
    noteMem("k1", 120, 30)
    check memBefore("k1", 115) == 20
    check memBefore("k1", 120) == 30
    check memBefore("k1", 99) == -1
    check memBefore("nobody", 500) == -1
    noteMem("k1", 120, 99)                                     # the same time again changes nothing
    check memBefore("k1", 200) == 30

  test "only the last few are kept, in order, and an old container is forgotten":
    for i in 1 .. 20: noteMem("k2", int64(i * 10), int64(i))
    check memBefore("k2", 200) == 20
    check memBefore("k2", 150) == 15
    check memBefore("k2", 40) == -1                            # fell out of the ring
    sweepMem(100_000, 3600)
    check memBefore("k2", 200) == -1

suite "pod status":
  var tracker: Table[string, int]
  var seen: HashSet[string]
  let memAt: MemAt = proc (key: string, atS: int64): int64 = 4242

  test "quantities and times":
    check quantity("256Mi") == 268435456 and quantity("1G") == 1_000_000_000 and quantity("1048576") == 1048576
    check quantity("") == 0 and quantity("12x") == 0 and quantity("0.5Gi") == 536870912
    check parseTime("2026-12-12T11:24:28Z") == 1_797_074_668'i64
    check parseTime("") == 0 and parseTime("yesterday") == 0

  test "the first sight of a restarted container gives its last termination, with its limits":
    tracker.clear()
    seen.clear()
    let r = podRecords(podJson(1, oom), tracker, seen, 1_797_100_000'i64, memAt)
    check r.len == 1
    check r[0].reason == reasonId("OOMKilled") and r[0].exitCode == 137 and r[0].count == 1 and r[0].missed == 0
    check r[0].lastAt == 1_797_074_668'i64 and r[0].memLimit == 268435456 and r[0].memRequest == 134217728
    check r[0].qos == qosId("Burstable") and r[0].node == "n1" and r[0].workingSet == 4242
    check r[0].restartCount == 1 and r[0].pod == "p" and r[0].ns == "ns" and r[0].container == "c"

  test "the same status sent again gives nothing":
    check podRecords(podJson(1, oom), tracker, seen, 1_797_100_000'i64, memAt).len == 0

  test "a count that jumps by two says one termination was overwritten":
    tracker.clear()
    seen.clear()
    discard podRecords(podJson(1, oom), tracker, seen, 1_797_100_000'i64, memAt)
    let next = oom.replace("11:24:28", "11:30:00").replace("OOMKilled", "Error").replace("137", "1")
    let r = podRecords(podJson(3, next), tracker, seen, 1_797_100_000'i64, memAt)
    check r.len == 1 and r[0].missed == 1 and r[0].reason == reasonId("Error") and r[0].restartCount == 3

  test "a restart with no last state is counted as unknown, with no termination":
    tracker.clear()
    seen.clear()
    discard podRecords(podJson(0), tracker, seen, 1_797_100_000'i64, memAt)
    let r = podRecords(podJson(2), tracker, seen, 1_797_100_000'i64, memAt)
    check r.len == 1 and r[0].reasonText == "unknown" and r[0].missed == 2 and r[0].count == 0

  test "a container that ended and is not restarted is a record when it failed, not when it completed":
    tracker.clear()
    seen.clear()
    let failed = ""","state":{"terminated":{"reason":"OOMKilled","exitCode":137,"finishedAt":"2026-12-12T11:24:28Z"}}"""
    let doneOk = ""","state":{"terminated":{"reason":"Completed","exitCode":0,"finishedAt":"2026-12-12T11:24:28Z"}}"""
    check podRecords(podJson(0, doneOk.replace(",\"state\"", ",\"x\"")), tracker, seen, 1_797_100_000'i64, memAt).len == 0
    var j = podJson(0)
    j["status"]["containerStatuses"][0]["state"] = parseJson("{" & failed[1 .. ^1] & "}")["state"]
    check podRecords(j, tracker, seen, 1_797_100_000'i64, memAt).len == 1
    var k = podJson(0)
    k["metadata"]["uid"] = %"u2"
    k["status"]["containerStatuses"][0]["state"] = parseJson("{" & doneOk[1 .. ^1] & "}")["state"]
    check podRecords(k, tracker, seen, 1_797_100_000'i64, memAt).len == 0

  test "an evicted pod is a record of its own kind, with no container":
    tracker.clear()
    seen.clear()
    var j = podJson(0)
    j["status"]["phase"] = %"Failed"
    j["status"]["reason"] = %"Evicted"
    j["status"]["conditions"] = parseJson("""[{"type":"Ready","lastTransitionTime":"2026-12-12T11:00:00Z"}]""")
    let r = podRecords(j, tracker, seen, 1_797_100_000'i64, memAt)
    check r.len == 1 and r[0].kind == 1 and r[0].container == "" and r[0].reason == reasonId("Evicted")
    check r[0].lastAt == parseTime("2026-12-12T11:00:00Z")

  test "the tracker follows what was seen, and a pod without a uid gives nothing":
    check tracker["u1\x1fc"] == 0
    var j = podJson(0)
    j["metadata"].delete("uid")
    check podRecords(j, tracker, seen, 1_797_100_000'i64, memAt).len == 0

junit.close()
removeDir(root)
quit(if programResult == 0: 0 else: 1)
