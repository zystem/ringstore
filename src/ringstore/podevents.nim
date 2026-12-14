## Terminations of containers, read from the status of pods as the API server changes it (docs/read-api.md,
## `events`). Kubernetes keeps only the LAST termination of a container (`lastState`) and a count
## (`restartCount`): a second restart before we look overwrites the first. So this does not poll: a thread
## lists the pods once and then WATCHES them, so a status is read when the kubelet writes it. When the
## count jumps by more than one, the ones that were overwritten are counted as `missed` in the record of the
## one that is left. The kubelet writes the status some time after the kill, and two restarts in one write
## cannot be told apart: that is the limit.
##
## `podRecords` is the pure part (a pod as JSON in, records out); `watchPods` is the thread.

import std/[json, os, sets, strutils, tables, times]
import events, http, tls

type MemAt* = proc (key: string, atS: int64): int64 {.closure, gcsafe.}

proc parseTime*(s: string): int64 =
  ## Unix seconds of an RFC 3339 time with a Z ("2026-12-12T11:24:28Z"); 0 when it is not one.
  if s.len == 0: return 0
  try:
    parse(s, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc()).toTime.toUnix
  except TimeParseError, ValueError:
    0

proc quantity*(s: string): int64 =
  ## Bytes of a Kubernetes quantity ("512Mi", "1G", "1048576"); 0 when it is not one.
  var i = 0
  while i < s.len and (s[i] in {'0' .. '9'} or s[i] == '.'): inc i
  if i == 0: return 0
  var n: float
  try:
    n = parseFloat(s[0 ..< i])
  except ValueError:
    return 0
  let unit = s[i .. ^1]
  let mult = case unit
    of "", "B": 1.0
    of "k": 1e3
    of "M": 1e6
    of "G": 1e9
    of "T": 1e12
    of "P": 1e15
    of "E": 1e18
    of "Ki": 1024.0
    of "Mi": 1048576.0
    of "Gi": 1073741824.0
    of "Ti": 1099511627776.0
    of "Pi": 1125899906842624.0
    of "Ei": 1152921504606846976.0
    of "m": 0.001
    else: -1.0
  if mult < 0: return 0
  int64(n * mult)

proc memoryOf(spec: JsonNode, container, which: string): int64 =
  for c in spec{"containers"}.getElems:
    if c{"name"}.getStr == container:
      return quantity(c{"resources", which, "memory"}.getStr)

proc podRecords*(pod: JsonNode, tracker: var Table[string, int], seen: var HashSet[string],
                 nowS: int64, memAt: MemAt): seq[EventRec] =
  ## The records a pod's status gives now. `tracker` holds, for each container (uid and name), the largest
  ## restart count already looked at; `seen` the ids already given out (a status is sent many times).
  let md = pod{"metadata"}
  let uid = md{"uid"}.getStr
  if uid.len == 0: return
  let ns = md{"namespace"}.getStr
  let name = md{"name"}.getStr
  let spec = pod{"spec"}
  let status = pod{"status"}
  let node = spec{"nodeName"}.getStr
  let qos = qosId(status{"qosClass"}.getStr)
  template give(rec: EventRec) =
    let given = rec
    if recId(given) notin seen:
      seen.incl recId(given)
      result.add given
  if status{"phase"}.getStr == "Failed" and status{"reason"}.getStr == "Evicted":
    var at = 0'i64
    for cond in status{"conditions"}.getElems: at = max(at, parseTime(cond{"lastTransitionTime"}.getStr))
    if at == 0: at = nowS
    give EventRec(kind: 1, reason: reasonId("Evicted"), qos: qos, ns: ns, pod: name, uid: uid, node: node,
                  hour: at div 3600, firstAt: at, lastAt: at, count: 1, workingSet: -1)
  for cs in status{"containerStatuses"}.getElems:
    let cname = cs{"name"}.getStr
    let cur = cs{"restartCount"}.getInt
    let tkey = uid & "\x1f" & cname
    let prev = tracker.getOrDefault(tkey, -1)
    proc make(t: JsonNode, missed: int): EventRec =
      var at = parseTime(t{"finishedAt"}.getStr)
      if at == 0: at = nowS
      let reason = t{"reason"}.getStr
      result = EventRec(kind: 0, reason: reasonId(reason), qos: qos, exitCode: t{"exitCode"}.getInt,
                        ns: ns, pod: name, uid: uid, container: cname, node: node, hour: at div 3600,
                        firstAt: at, lastAt: at, count: 1, missed: missed, restartCount: cur,
                        memLimit: memoryOf(spec, cname, "limits"), memRequest: memoryOf(spec, cname, "requests"))
      if result.reason == 0: result.reasonText = reason
      result.workingSet = (if memAt == nil: -1'i64 else: memAt(ns & "\x1f" & name & "\x1f" & cname, at))
    let lastT = cs{"lastState", "terminated"}
    let nowT = cs{"state", "terminated"}
    if prev < 0 or cur > prev:
      let missed = if prev >= 0: cur - prev - 1 else: 0
      if lastT != nil and lastT.kind == JObject:
        give make(lastT, missed)
      elif prev >= 0:
        # a restart with no `lastState`: nothing to say about why
        var r = make(newJObject(), cur - prev)
        r.count = 0
        r.reasonText = "unknown"
        give r
    if nowT != nil and nowT.kind == JObject and (nowT{"exitCode"}.getInt != 0 or nowT{"reason"}.getStr != "Completed"):
      give make(nowT, 0)        # a container that is not restarted (restartPolicy), or not yet
    tracker[tkey] = max(prev, cur)

proc forget(pod: JsonNode, tracker: var Table[string, int]) =
  let uid = pod{"metadata", "uid"}.getStr
  for cs in pod{"status", "containerStatuses"}.getElems:
    tracker.del uid & "\x1f" & cs{"name"}.getStr

# ---------------------------------------------------------------- the thread

type WatchArgs* = object
  host*: string
  port*: int
  serverName*, tokenFile*: string
  caPem*, certPem*, keyPem*: string
  dir*: string

const
  WatchSeconds = 300      ## the server ends a watch after this; the thread watches again from the last version
  ListPage = 2            ## pods in one page of the first list. A page is read whole and parsed into a JSON tree, and a
                          ## real pod is large (managed fields, statuses), so the page size sets the peak of memory of the
                          ## start: 20 pods gave a peak of 10.9 MiB, 5 gave 7.2, 2 gave 6.4, 1 gave 6.0 (the replica as a
                          ## whole, against a cluster of 148 containers: docs/measurements/2026-12-14-admin-home.md)
  MaxJson = 4 shl 20

proc bytesOf(line: openArray[char]): string =
  result = newString(line.len)
  for i, ch in line: result[i] = ch

proc watchPods*(a: WatchArgs) {.thread.} =
  var c = HttpClient(host: a.host, port: a.port, serverName: a.serverName, tokenFile: a.tokenFile)
  c.tls = newTlsClient(a.caPem, a.certPem, a.keyPem)
  c.timeoutMs = 120_000
  var tracker = loadTracker(a.dir)
  var seen = initHashSet[string]()
  var rv = ""
  var failures = 0
  let memAt: MemAt = proc (key: string, atS: int64): int64 = memBefore(key, atS)
  proc nowS(): int64 = int64(epochTime())
  proc handle(pod: JsonNode) =
    let recs = podRecords(pod, tracker, seen, nowS(), memAt)
    if recs.len > 0:
      bump(evSeen, recs.len)
      discard addRecords(a.dir, recs)
    if seen.len > 200_000: seen.clear()
  while true:
    try:
      if rv.len == 0:
        bump(evRelists)
        var cont = ""
        while true:
          var body = ""
          let onPage = proc (line: openArray[char]) = body.add bytesOf(line)
          var status = 0
          {.cast(gcsafe).}:
            status = c.get("/api/v1/pods?limit=" & $ListPage & (if cont.len > 0: "&continue=" & cont else: ""),
                           "application/json", onPage, maxLine = MaxJson)
          if status != 200: raise newException(HttpError, "list pods: HTTP " & $status)
          let j = parseJson(body)
          for item in j{"items"}.getElems: handle(item)
          rv = j{"metadata", "resourceVersion"}.getStr
          cont = j{"metadata", "continue"}.getStr
          if cont.len == 0: break
      var newRv = rv
      var expired = false
      let path = "/api/v1/pods?watch=1&allowWatchBookmarks=true&timeoutSeconds=" & $WatchSeconds &
                 "&resourceVersion=" & rv
      let onWatch = proc (line: openArray[char]) =
        if line.len == 0: return
        let j = parseJson(bytesOf(line))
        case j{"type"}.getStr
        of "BOOKMARK": newRv = j{"object", "metadata", "resourceVersion"}.getStr
        of "ERROR": expired = true
        of "ADDED", "MODIFIED":
          handle(j{"object"})
          newRv = j{"object", "metadata", "resourceVersion"}.getStr
        of "DELETED":
          forget(j{"object"}, tracker)
          newRv = j{"object", "metadata", "resourceVersion"}.getStr
        else: discard
      var status = 0
      {.cast(gcsafe).}:
        status = c.get(path, "application/json", onWatch, maxLine = MaxJson)
      if status == 410 or expired:
        rv = ""
      elif status != 200:
        raise newException(HttpError, "watch pods: HTTP " & $status)
      else:
        if newRv.len > 0: rv = newRv
      failures = 0
    except CatchableError as e:
      bump(evErrors)
      inc failures
      stderr.writeLine "events: ", e.msg
      if failures >= 3: rv = ""       # a watch that keeps failing starts again from a list
      sleep(5000)
    sleep(1000)
