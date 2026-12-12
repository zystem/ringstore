## Lanes: the series of a workload stitched at read time. A series key keeps
## the node and the pod (metric \x1f node \x1f namespace \x1f pod \x1f
## container), so a pod that is replaced or moved starts new series. A lane is
## one replica of a workload over time:
##
##   StatefulSet   the ordinal (pod name suffix): web-0 on any node is lane 0
##   DaemonSet     the node: every pod of the set on that node
##   Deployment,   interchangeable replicas: a pod takes the lane that became
##   ReplicaSet    free last before it started; when none is free, the lane of
##                 a pod that ends within `grace` seconds after it started (a
##                 rolling update); else a new lane. A 1-replica Deployment is
##                 one lane.
##   other         one lane per pod
##
## In a lane the pieces (one per series: pod, node) are in time order and do
## not overlap: a piece ends before the first point of the next one. All
## containers of a pod share its lane. Lane names depend on the window asked
## for (lanes are numbered in the order they first appear in it).
##
## Answer, one item per line (fields that are empty are written "-"):
##   lane <namespace> <kind> <workload> <lane> <container>
##   piece <pod> <node> <first unix> <last unix>
##   <unix> <value>
## Counters (the cpu metrics) restart at a piece of another pod: a client
## that computes rates starts again at each piece line.

import std/[algorithm, sequtils, strutils, tables]
import store, owners

type
  LaneQuery* = object
    metric*: string            ## ccpu, cmem, pcpu, pmem, ncpu, nmem
    container*: string         ## "" = every container
    level*, agg*: int
    fromS*, toS*: int64
    grace*: int64              ## seconds, see the top
  Series = object
    key: string
    node, ns, pod, container: string
    first, last: int64
  LineEmit* = proc (line: string) {.closure, gcsafe.}
  Group = object               ## one workload
    ns, kind, name: string
    series: seq[Series]

const PodMetrics = ["pcpu", "pmem"]
const ContainerMetrics = ["ccpu", "cmem", "crate", "cstart", "cthr", "cthrs", "crss", "ccache", "cfail", "crd", "cwr", "cpsic", "cpsim", "cpsimf", "cpsii"]
const NodeMetrics* = ["ncpu", "nmem"]
const Metrics* = ["ccpu", "cmem", "crate", "cstart", "cthr", "cthrs", "crss", "ccache", "cfail", "crd", "cwr", "cpsic", "cpsim", "cpsimf", "cpsii", "pcpu", "pmem", "ncpu", "nmem"]

proc dash(s: string): string = (if s.len == 0: "-" else: s)

proc span(dir: string, s: var Series, q: LaneQuery): bool =
  ## First and last time of a series in the window; false when it has none.
  let h = history(dir, s.key, q.level, q.agg, q.fromS, q.toS)
  if h.len == 0: return false
  s.first = h[0][0]
  s.last = h[^1][0]
  true

proc ordinal(pod: string): string =
  let i = pod.rfind('-')
  if i >= 0 and i + 1 < pod.len and pod[i + 1 .. ^1].allCharsInSet(Digits):
    pod[i + 1 .. ^1]
  else: pod

proc laneNames(g: Group, grace: int64): Table[string, string] =
  ## pod -> lane name.
  var podFirst, podLast: Table[string, int64]
  var podNode: Table[string, string]
  for s in g.series:
    if s.pod notin podFirst or s.first < podFirst[s.pod]:
      podFirst[s.pod] = s.first
      podNode[s.pod] = s.node
    podLast[s.pod] = max(podLast.getOrDefault(s.pod, low(int64)), s.last)
  var pods = toSeq(podFirst.keys)
  pods.sort(proc (a, b: string): int =
    result = cmp(podFirst[a], podFirst[b])
    if result == 0: result = cmp(a, b))
  case g.kind
  of "StatefulSet":
    for p in pods: result[p] = ordinal(p)
  of "DaemonSet":
    for p in pods: result[p] = podNode[p]
  of "Deployment", "ReplicaSet":
    var ends: seq[int64]                  # per lane: last time of its pod
    for p in pods:
      let s = podFirst[p]
      var best = -1
      for i, e in ends:                   # free: the one freed last
        if e < s and (best < 0 or e > ends[best]): best = i
      if best < 0:
        for i, e in ends:                 # taken over: the one ending first
          if e >= s and e <= s + grace and (best < 0 or e < ends[best]): best = i
      if best < 0:
        best = ends.len
        ends.add low(int64)
      ends[best] = podLast[p]
      result[p] = $best
  else:
    for p in pods: result[p] = p

proc emitGroup(dir: string, g: Group, q: LaneQuery, emit: LineEmit) =
  let lanes = laneNames(g, q.grace)
  # (lane, container) -> pieces in time order
  var byLane: Table[(string, string), seq[Series]]
  for s in g.series: byLane.mgetOrPut((lanes[s.pod], s.container), @[]).add s
  var keys = toSeq(byLane.keys)
  keys.sort(proc (a, b: (string, string)): int =
    # numeric lanes in number order, then the rest by name
    let na = a[0].allCharsInSet(Digits) and a[0].len > 0
    let nb = b[0].allCharsInSet(Digits) and b[0].len > 0
    if na and nb: result = cmp(parseBiggestInt(a[0]), parseBiggestInt(b[0]))
    elif na != nb: result = (if na: -1 else: 1)
    else: result = cmp(a[0], b[0])
    if result == 0: result = cmp(a[1], b[1]))
  for k in keys:
    var pieces = byLane[k]
    pieces.sort(proc (a, b: Series): int =
      result = cmp(a.first, b.first)
      if result == 0: result = cmp(a.pod, b.pod))
    emit("lane " & g.ns.dash & " " & g.kind & " " & g.name & " " & k[0].dash & " " & k[1].dash)
    for i, p in pieces:
      let until = if i + 1 < pieces.len: pieces[i + 1].first - 1 else: q.toS
      if until < p.first: continue        # wholly covered by the next piece
      let h = history(dir, p.key, q.level, q.agg, p.first, until)
      if h.len == 0: continue
      emit("piece " & p.pod.dash & " " & p.node.dash & " " & $h[0][0] & " " & $h[^1][0])
      for (t, v) in h: emit($t & " " & $v)

proc collect(dir: string, q: LaneQuery,
             want: proc (node, ns, pod: string, owner: Owner): bool {.closure, gcsafe.}): seq[Group] =
  ## Series of the metric (and container) that `want` keeps, grouped by
  ## workload, each with its first and last time in the window.
  let owners = ownersIn(dir, q.level, q.fromS, q.toS)
  var groups: Table[(string, string, string), Group]
  for key in seriesKeys(dir, q.level, q.fromS, q.toS):
    let f = key.split('\x1f')
    if f.len != 5 or f[0] != q.metric: continue
    if q.container.len > 0 and f[4] != q.container: continue
    let owner: Owner = if q.metric in NodeMetrics: (kind: "Node", name: f[1])
                else: owners.getOrDefault(f[2] & '\x1f' & f[3], (kind: "Pod", name: f[3]))
    if not want(f[1], f[2], f[3], owner): continue
    var s = Series(key: key, node: f[1], ns: f[2], pod: f[3], container: f[4])
    if not span(dir, s, q): continue
    let gk = (f[2], owner.kind, owner.name)
    if gk notin groups: groups[gk] = Group(ns: f[2], kind: owner.kind, name: owner.name)
    groups[gk].series.add s
  for _, g in groups: result.add g
  result.sort(proc (a, b: Group): int =
    result = cmp(a.ns, b.ns)
    if result == 0: result = cmp(a.kind, b.kind)
    if result == 0: result = cmp(a.name, b.name))

proc workloadLines*(dir, ns, kind, name: string, q: LaneQuery, emit: LineEmit) =
  ## The lanes of one workload, on every node.
  doAssert q.metric in PodMetrics or q.metric in ContainerMetrics
  for g in collect(dir, q, proc (node, n, pod: string, o: Owner): bool =
      n == ns and o.kind == kind and o.name == name):
    emitGroup(dir, g, q, emit)

proc nodeLines*(dir, node: string, q: LaneQuery, emit: LineEmit) =
  ## The node's own series (ncpu, nmem), or the lanes of every workload with
  ## pods on that node, lanes counted among the pods on that node only.
  for g in collect(dir, q, proc (n, ns, pod: string, o: Owner): bool = n == node):
    emitGroup(dir, g, q, emit)
