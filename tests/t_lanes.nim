## Lanes: owners of pods, windowed history, and the stitching of a workload's
## series into lanes (Deployment, StatefulSet, DaemonSet, pods without an
## owner), for a workload and for a node. Results: build/t_lanes.xml (JUnit).

import std/[json, os, sequtils, streams, strutils, tables, unittest]
import ringstore/[lanes, owners, store]

let junit = newJUnitOutputFormatter(newFileStream("build/t_lanes.xml", fmWrite))
addOutputFormatter(junit)

let dir = getTempDir() / "ringstore-t-lanes"
const base = 1_000_000'i64 * 2880
proc sec(o: int64): int64 = (base + o) * 10

type Run = tuple[metric, node, ns, pod, container: string, fromO, toO: int64, v: float64]

proc build(runs: seq[Run], owned: seq[(string, string, Owner)]) =
  ## One sample per slot of every run (value v + offset), windows flushed.
  removeDir(dir)
  var st = newStore(dir, 6, defaultLevels(10, 0, 0))
  st.setOwners(owned)
  for slot in base ..< base + 300:
    for r in runs:
      let o = slot - base
      if o >= r.fromO and o <= r.toO:
        st.add([r.metric, r.node, r.ns, r.pod, r.container].join("\x1f"), slot,
               r.v + float64(o))
    if (slot + 1) mod 6 == 0: st.flush()
  st.flush()
  check st.writeErrors == 0
  st.close()

proc q(metric: string, container = "", fromS = low(int64), toS = high(int64)): LaneQuery =
  LaneQuery(metric: metric, container: container, fromS: fromS, toS: toS, grace: 600)

proc lines(f: proc (emit: LineEmit)): seq[string] =
  var res: seq[string]
  f(proc (l: string) {.gcsafe.} =
    {.cast(gcsafe).}: res.add l)
  res

proc heads(ls: seq[string]): seq[string] =
  ## Only the lane and piece lines.
  ls.filterIt(it.startsWith("lane ") or it.startsWith("piece "))

suite "owners":
  test "the workload comes from ownerReferences and pod-template-hash":
    let dep = parseJson("""{"name":"web-7d9f-abcde","labels":{"pod-template-hash":"7d9f"},
      "ownerReferences":[{"kind":"ReplicaSet","name":"web-7d9f","controller":true}]}""")
    check ownerOf(dep) == (kind: "Deployment", name: "web")
    let rs = parseJson("""{"name":"x-abcde",
      "ownerReferences":[{"kind":"ReplicaSet","name":"x","controller":true}]}""")
    check ownerOf(rs) == (kind: "ReplicaSet", name: "x")
    let sts = parseJson("""{"name":"db-0","ownerReferences":[
      {"kind":"Foo","name":"f","controller":false},
      {"kind":"StatefulSet","name":"db","controller":true}]}""")
    check ownerOf(sts) == (kind: "StatefulSet", name: "db")
    check ownerOf(parseJson("""{"name":"lonely"}""")) == (kind: "Pod", name: "lonely")

  test "an owner table round-trips, and the first record of a pod stays":
    var t: OwnerTable
    t[podKey("ns", "a")] = (kind: "DaemonSet", name: "agent")
    t[podKey("kube-system", "b")] = (kind: "Node", name: "n1")
    var back: OwnerTable
    back[podKey("ns", "a")] = (kind: "Pod", name: "a")      # already known
    decodeOwners(encodeOwners(t), back)
    check back.len == 2
    check back[podKey("ns", "a")] == (kind: "Pod", name: "a")
    check back[podKey("kube-system", "b")] == (kind: "Node", name: "n1")
    expect ValueError:
      decodeOwners(@[5'u8, 0, 65], back)                   # says 5 bytes, has 1

  test "owners live in the window files and go up with a sealed span":
    build(@[("pmem", "n1", "ns", "web-a-1", "", 0'i64, 299'i64, 0.0)],
          @[("ns", "web-a-1", (kind: "Deployment", name: "web"))])
    check ownersIn(dir, 0, sec(0), sec(5)) ==
          {podKey("ns", "web-a-1"): (kind: "Deployment", name: "web")}.toTable
    check ownersIn(dir, 0, sec(400), sec(500)).len == 0     # no file there
    var st = newStore(dir, 6, defaultLevels(10, 0, 0))
    st.maintain((base + 2880) * 10)                         # seals span 0
    st.close()
    check ownersIn(dir, 1, low(int64), high(int64)).len == 1

suite "windowed history":
  test "a window gives the same points as the full history cut to it":
    build(@[("pmem", "n1", "ns", "p", "", 0'i64, 299'i64, 0.0)], @[])
    let all = history(dir, "pmem\x1fn1\x1fns\x1fp\x1f")
    check all.len == 300
    let w = history(dir, "pmem\x1fn1\x1fns\x1fp\x1f", fromS = sec(45), toS = sec(200))
    check w == all.filterIt(it[0] >= sec(45) and it[0] <= sec(200))

let depWeb = (kind: "Deployment", name: "web")
let stsDb = (kind: "StatefulSet", name: "db")
let dsAgent = (kind: "DaemonSet", name: "agent")

suite "lanes":
  test "a 1-replica Deployment through a rolling update is one lane":
    # web-1 on n1 to 99; web-2 (a new ReplicaSet) on n2 from 90: overlap 100 s
    build(@[("pmem", "n1", "ns", "web-a-1", "", 0'i64, 99'i64, 1000.0),
            ("pmem", "n2", "ns", "web-b-2", "", 90'i64, 199'i64, 2000.0)],
          @[("ns", "web-a-1", depWeb), ("ns", "web-b-2", depWeb)])
    let ls = lines(proc (e: LineEmit) = workloadLines(dir, "ns", "Deployment", "web", q("pmem"), e))
    check heads(ls) == @["lane ns Deployment web 0 -",
                         "piece web-a-1 n1 " & $sec(0) & " " & $sec(89),
                         "piece web-b-2 n2 " & $sec(90) & " " & $sec(199)]
    # the new pod's values from its first point on
    check $sec(90) & " " & $2090.0 in ls
    check ls.len == 3 + 200

  test "two replicas: a replaced pod takes the lane that became free":
    build(@[("pmem", "n1", "ns", "web-a-1", "", 0'i64, 199'i64, 0.0),
            ("pmem", "n2", "ns", "web-a-2", "", 0'i64, 99'i64, 0.0),
            ("pmem", "n2", "ns", "web-a-3", "", 170'i64, 199'i64, 0.0)],
          @[("ns", "web-a-1", depWeb), ("ns", "web-a-2", depWeb), ("ns", "web-a-3", depWeb)])
    let h = heads(lines(proc (e: LineEmit) =
      workloadLines(dir, "ns", "Deployment", "web", q("pmem"), e)))
    check h == @["lane ns Deployment web 0 -",
                 "piece web-a-1 n1 " & $sec(0) & " " & $sec(199),
                 "lane ns Deployment web 1 -",
                 "piece web-a-2 n2 " & $sec(0) & " " & $sec(99),
                 "piece web-a-3 n2 " & $sec(170) & " " & $sec(199)]

  test "a pod that starts while all lanes are busy for longer than grace gets a new lane":
    build(@[("pmem", "n1", "ns", "web-a-1", "", 0'i64, 299'i64, 0.0),
            ("pmem", "n2", "ns", "web-a-2", "", 100'i64, 299'i64, 0.0)],
          @[("ns", "web-a-1", depWeb), ("ns", "web-a-2", depWeb)])
    let h = heads(lines(proc (e: LineEmit) =
      workloadLines(dir, "ns", "Deployment", "web", q("pmem"), e)))
    check h.filterIt(it.startsWith("lane")) ==
          @["lane ns Deployment web 0 -", "lane ns Deployment web 1 -"]

  test "StatefulSet: the ordinal is the lane, across nodes":
    build(@[("pmem", "n1", "ns", "db-0", "", 0'i64, 99'i64, 0.0),
            ("pmem", "n2", "ns", "db-0", "", 120'i64, 199'i64, 0.0),
            ("pmem", "n2", "ns", "db-1", "", 0'i64, 199'i64, 0.0)],
          @[("ns", "db-0", stsDb), ("ns", "db-1", stsDb)])
    let h = heads(lines(proc (e: LineEmit) =
      workloadLines(dir, "ns", "StatefulSet", "db", q("pmem"), e)))
    check h == @["lane ns StatefulSet db 0 -",
                 "piece db-0 n1 " & $sec(0) & " " & $sec(99),
                 "piece db-0 n2 " & $sec(120) & " " & $sec(199),
                 "lane ns StatefulSet db 1 -",
                 "piece db-1 n2 " & $sec(0) & " " & $sec(199)]

  test "DaemonSet: the node is the lane; containers get lanes of their own":
    build(@[("cmem", "n1", "ns", "agent-x", "main", 0'i64, 99'i64, 0.0),
            ("cmem", "n1", "ns", "agent-x", "side", 0'i64, 99'i64, 0.0),
            ("cmem", "n1", "ns", "agent-y", "main", 110'i64, 199'i64, 0.0),
            ("cmem", "n2", "ns", "agent-z", "main", 0'i64, 199'i64, 0.0)],
          @[("ns", "agent-x", dsAgent), ("ns", "agent-y", dsAgent), ("ns", "agent-z", dsAgent)])
    let h = heads(lines(proc (e: LineEmit) =
      workloadLines(dir, "ns", "DaemonSet", "agent", q("cmem"), e)))
    check h == @["lane ns DaemonSet agent n1 main",
                 "piece agent-x n1 " & $sec(0) & " " & $sec(99),
                 "piece agent-y n1 " & $sec(110) & " " & $sec(199),
                 "lane ns DaemonSet agent n1 side",
                 "piece agent-x n1 " & $sec(0) & " " & $sec(99),
                 "lane ns DaemonSet agent n2 main",
                 "piece agent-z n2 " & $sec(0) & " " & $sec(199)]
    let one = heads(lines(proc (e: LineEmit) =
      workloadLines(dir, "ns", "DaemonSet", "agent", q("cmem", container = "side"), e)))
    check one == h[3 .. 4]

  test "the window cuts pieces and numbers lanes inside it":
    build(@[("pmem", "n1", "ns", "web-a-1", "", 0'i64, 99'i64, 0.0),
            ("pmem", "n1", "ns", "web-a-2", "", 150'i64, 299'i64, 0.0)],
          @[("ns", "web-a-1", depWeb), ("ns", "web-a-2", depWeb)])
    let h = heads(lines(proc (e: LineEmit) =
      workloadLines(dir, "ns", "Deployment", "web", q("pmem", fromS = sec(50), toS = sec(160)), e)))
    check h == @["lane ns Deployment web 0 -",
                 "piece web-a-1 n1 " & $sec(50) & " " & $sec(99),
                 "piece web-a-2 n1 " & $sec(150) & " " & $sec(160)]

  test "a node shows its own series, or the lanes of the pods it ran":
    build(@[("nmem", "n1", "", "", "", 0'i64, 199'i64, 0.0),
            ("pmem", "n1", "ns", "web-a-1", "", 0'i64, 99'i64, 0.0),
            ("pmem", "n2", "ns", "web-b-2", "", 90'i64, 199'i64, 0.0),
            ("pmem", "n1", "ns", "db-0", "", 0'i64, 199'i64, 0.0),
            ("pmem", "n1", "kube-system", "static-n1", "", 0'i64, 199'i64, 0.0)],
          @[("ns", "web-a-1", depWeb), ("ns", "web-b-2", depWeb), ("ns", "db-0", stsDb)])
    check heads(lines(proc (e: LineEmit) = nodeLines(dir, "n1", q("nmem"), e))) ==
          @["lane - Node n1 - -", "piece - n1 " & $sec(0) & " " & $sec(199)]
    # static-n1 has no owner record: a lane of its own, kind Pod
    check heads(lines(proc (e: LineEmit) = nodeLines(dir, "n1", q("pmem"), e))) ==
          @["lane kube-system Pod static-n1 static-n1 -",
            "piece static-n1 n1 " & $sec(0) & " " & $sec(199),
            "lane ns Deployment web 0 -",
            "piece web-a-1 n1 " & $sec(0) & " " & $sec(99),
            "lane ns StatefulSet db 0 -",
            "piece db-0 n1 " & $sec(0) & " " & $sec(199)]

junit.close()
quit(if programResult == 0: 0 else: 1)
