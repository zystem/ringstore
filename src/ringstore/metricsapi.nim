## The answers of the metrics.k8s.io/v1beta1 API (nodes and pods), from the
## snapshot of the last values (snapshot.nim). No I/O here: the request path
## goes in, JSON text comes out, so it is tested without a network. The
## listener is in server.nim (`serveApi`).
##
## CPU is the rate of the counter between the last two values (nanocores,
## "123n"); memory is the last working set ("456Ki"). The window of an
## answer is the time between those two values. A series whose last value is
## older than `maxAge` seconds is left out, and so is a counter that went
## back (a restart), a container with only one of the two, or a series with
## one value only. See docs/metrics-api.md.

import std/[algorithm, strutils, tables, times]
import snapshot, selector

const
  Group* = "metrics.k8s.io"
  Version* = "v1beta1"
  ApiBase* = "/apis/" & Group & "/" & Version

type
  Route* = enum
    rUnknown, rGroup, rResources, rNodes, rNode, rPods, rNsPods, rPod
  Parsed* = object
    route*: Route
    ns*, name*: string
  Use* = object
    node*, ns*, pod*, container*: string
    ts*: int64                 ## milliseconds, of the last value
    windowMs*: int64           ## milliseconds between the two values
    cpuNano*, memBytes*: int64

proc parseRoute*(path: string): Parsed =
  ## Which answer a path asks for.
  if path == "/apis/" & Group: return Parsed(route: rGroup)
  if path == ApiBase or path == ApiBase & "/": return Parsed(route: rResources)
  if not path.startsWith(ApiBase & "/"): return
  let parts = path[ApiBase.len + 1 .. ^1].split('/')
  if parts.len == 1 and parts[0] == "nodes": return Parsed(route: rNodes)
  if parts.len == 2 and parts[0] == "nodes" and parts[1].len > 0:
    return Parsed(route: rNode, name: parts[1])
  if parts.len == 1 and parts[0] == "pods": return Parsed(route: rPods)
  if parts.len == 3 and parts[0] == "namespaces" and parts[1].len > 0 and parts[2] == "pods":
    return Parsed(route: rNsPods, ns: parts[1])
  if parts.len == 4 and parts[0] == "namespaces" and parts[1].len > 0 and
      parts[2] == "pods" and parts[3].len > 0:
    return Parsed(route: rPod, ns: parts[1], name: parts[3])

# ---------------------------------------------------------------- uses

proc rate(e: Entry, nano: var int64, windowMs: var int64): bool =
  if e.prevTs <= 0 or e.ts <= e.prevTs or e.value < e.prevValue: return false
  windowMs = e.ts - e.prevTs
  nano = int64((e.value - e.prevValue) / (float64(windowMs) / 1000.0) * 1e9 + 0.5)
  true

proc fields(key: string): seq[string] = key.split('\x1f')

proc collect*(entries: openArray[Entry], nowSeconds, maxAge: int64,
              nodes, containers: var seq[Use]) =
  ## The nodes and the containers that have a fresh CPU rate and memory.
  nodes.setLen 0
  containers.setLen 0
  let minTs = (nowSeconds - maxAge) * 1000
  var cpu: Table[string, tuple[nano, windowMs, ts: int64]]
  var mem: Table[string, tuple[bytes: int64, ts: int64]]
  for e in entries:
    if e.ts < minTs or e.key.len < 6: continue
    let rest = e.key[5 .. ^1]
    case e.key[0 ..< 4]
    of "ccpu", "ncpu":
      var nano, windowMs: int64
      if e.rate(nano, windowMs): cpu[e.key[0 ..< 1] & rest] = (nano, windowMs, e.ts)
    of "cmem", "nmem":
      mem[e.key[0 ..< 1] & rest] = (int64(e.value), e.ts)
    else: discard
  for k, c in cpu:
    if k notin mem: continue
    let f = fields(k[1 .. ^1])          # node, namespace, pod, container
    if f.len != 4: continue
    let m = mem[k]
    var u = Use(node: f[0], ns: f[1], pod: f[2], container: f[3], ts: max(c.ts, m.ts),
                windowMs: c.windowMs, cpuNano: c.nano, memBytes: m.bytes)
    if k[0] == 'n': nodes.add u
    else: containers.add u
  nodes.sort(proc (a, b: Use): int = cmp(a.node, b.node))
  containers.sort(proc (a, b: Use): int =
    result = cmp(a.ns, b.ns)
    if result == 0: result = cmp(a.pod, b.pod)
    if result == 0: result = cmp(a.container, b.container))

# ---------------------------------------------------------------- JSON

proc q(s: string): string =
  ## A JSON string.
  result = "\""
  for ch in s:
    case ch
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    elif ch < ' ': result.add "\\u00" & toHex(ord(ch), 2).toLowerAscii
    else: result.add ch
  result.add "\""

proc stamp*(seconds: int64): string =
  fromUnix(seconds).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc usage(cpuNano, memBytes: int64): string =
  "{\"cpu\":\"" & $cpuNano & "n\",\"memory\":\"" & $(memBytes div 1024) & "Ki\"}"

proc duration(ms: int64): string =
  ## A Go duration in seconds: "10s", "10.02s".
  result = $(ms div 1000)
  let frac = ms mod 1000
  if frac > 0:
    var f = align($frac, 3, '0')
    f.removeSuffix('0')
    result.add "." & f
  result.add "s"

proc nodeJson*(u: Use): string =
  let ts = stamp(u.ts div 1000)
  "{\"metadata\":{\"name\":" & q(u.node) & ",\"creationTimestamp\":\"" & ts &
    "\"},\"timestamp\":\"" & ts & "\",\"window\":\"" & duration(u.windowMs) & "\",\"usage\":" &
    usage(u.cpuNano, u.memBytes) & "}"

type PodUse* = object
  ns*, pod*: string
  ts*, windowMs*: int64
  containers*: seq[Use]

proc groupPods*(containers: openArray[Use]): seq[PodUse] =
  ## The containers (sorted by namespace, pod, container) grouped by pod.
  for c in containers:
    if result.len == 0 or result[^1].ns != c.ns or result[^1].pod != c.pod:
      result.add PodUse(ns: c.ns, pod: c.pod)
    result[^1].containers.add c
    if c.ts >= result[^1].ts:
      result[^1].ts = c.ts
      result[^1].windowMs = c.windowMs

proc podJson*(p: PodUse): string =
  let ts = stamp(p.ts div 1000)
  result = "{\"metadata\":{\"name\":" & q(p.pod) & ",\"namespace\":" & q(p.ns) &
    ",\"creationTimestamp\":\"" & ts & "\"},\"timestamp\":\"" & ts & "\",\"window\":\"" &
    duration(p.windowMs) & "\",\"containers\":["
  for i, c in p.containers:
    if i > 0: result.add ','
    result.add "{\"name\":" & q(c.container) & ",\"usage\":" & usage(c.cpuNano, c.memBytes) & "}"
  result.add "]}"

const
  NodeListHead* = "{\"kind\":\"NodeMetricsList\",\"apiVersion\":\"" & Group & "/" & Version &
                  "\",\"metadata\":{},\"items\":["
  PodListHead* = "{\"kind\":\"PodMetricsList\",\"apiVersion\":\"" & Group & "/" & Version &
                 "\",\"metadata\":{},\"items\":["
  ListTail* = "]}"

proc withKind*(item, kind: string): string =
  ## A single object: the item with its kind and apiVersion in front.
  "{\"kind\":\"" & kind & "\",\"apiVersion\":\"" & Group & "/" & Version & "\"," & item[1 .. ^1]

proc status*(code: int, reason, message: string): string =
  "{\"kind\":\"Status\",\"apiVersion\":\"v1\",\"metadata\":{},\"status\":\"Failure\"," &
    "\"message\":" & q(message) & ",\"reason\":" & q(reason) & ",\"code\":" & $code & "}"

const
  GroupDoc* = "{\"kind\":\"APIGroup\",\"apiVersion\":\"v1\",\"name\":\"" & Group &
    "\",\"versions\":[{\"groupVersion\":\"" & Group & "/" & Version & "\",\"version\":\"" & Version &
    "\"}],\"preferredVersion\":{\"groupVersion\":\"" & Group & "/" & Version & "\",\"version\":\"" &
    Version & "\"}}"
  ResourcesDoc* = "{\"kind\":\"APIResourceList\",\"apiVersion\":\"v1\",\"groupVersion\":\"" &
    Group & "/" & Version & "\",\"resources\":[" &
    "{\"name\":\"nodes\",\"singularName\":\"\",\"namespaced\":false,\"kind\":\"NodeMetrics\",\"verbs\":[\"get\",\"list\"]}," &
    "{\"name\":\"pods\",\"singularName\":\"\",\"namespaced\":true,\"kind\":\"PodMetrics\",\"verbs\":[\"get\",\"list\"]}]}"

proc selectPods*(s: var Snapshot, sel: Selector, pods: seq[PodUse]): seq[PodUse] =
  ## The pods whose labels match. A pod no listing has is left out (its
  ## labels are not known, so the selector cannot be answered for it).
  if sel.len == 0: return pods
  var labels = ""
  for p in pods:
    if s.podLabels(p.ns, p.pod, labels) and sel.matches(labels):
      result.add p
