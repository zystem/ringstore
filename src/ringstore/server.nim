## Read API over mutual TLS, served from a thread of its own. It reads only
## files of the data directory (window files and sealed segments, written once
## and renamed into place), so it shares no memory with the scraping loop.
## One connection at a time; HTTP/1.1, one request per connection. The
## metrics.k8s.io listener (`serveApi`, below) is a second thread with an
## identity of its own; it reads the snapshot of snapshot.nim, the one place
## where memory is shared.
##
##   GET /healthz                               ok (the process is up)
##   GET /readyz                                200 when ready, else 503 and why (ready.nim)
##   GET /v1/series                             one key per line, fields by tab:
##                                              the series kept on level 0
##   GET /v1/range?key=K&from=UNIX&to=UNIX[&level=N][&agg=last|min|max|avg|count]
##                                              "<unix seconds> <value>" lines
##   GET /v1/workload?namespace=NS&kind=K&name=N&metric=M   } lanes, see lanes.nim
##   GET /v1/node?node=NODE&metric=M                         }
##       [&container=C][&from=UNIX&to=UNIX][&level=N][&agg=A][&grace=600]
##   GET /v1/events[?kind=terminated|evicted][&reason=R][&namespace=NS][&from=UNIX][&to=UNIX]
##                                              the log of terminations (events.nim, docs/read-api.md)
##   GET /v1/events/days, /v1/events/day?day=YYYYMMDD    } the same log, for replica repair
##   GET /v1/repair/units?level=0                         } replica repair,
##   GET /v1/repair/presence?level=0&first=F&slots=N      } see repair.nim
##   GET /v1/repair/fetch?level=0&first=F&slots=N&keys=H,H,...
##
## The client must present a certificate from the CA given to the server.

import std/[atomics, nativesockets, net, strutils, tables, times, uri]
import tls, store, repair, lanes, ready, snapshot, metricsapi, selector, readapi, events

type ServerArgs* = object
  dir*: string
  caPem*, certPem*, keyPem*: string
  port*: int          ## 0 = a free port chosen by the kernel
  bindAddr*: string   ## the address to listen on; "" = all IPv4 addresses (0.0.0.0)
  workers*: int       ## threads that serve `port`, each one connection at a time; < 1 = 1
  probe*: bool        ## a listener of its own for /healthz and /readyz, on 127.0.0.1 (`probePort`)
  probePort*: int     ## 0 = a free port chosen by the kernel

var boundPort*: Atomic[int]     ## the port in use, once listening (tests read it)
var boundProbePort*: Atomic[int] ## the port of the probe listener, once listening
var readyState*: Atomic[int]    ## a NotReady value, set by the scraping loop (0 = ready)
var apiPort*: Atomic[int]       ## the port of the metrics API, once listening
var served*: Atomic[int]        ## requests answered
var refused*: Atomic[int]       ## connections dropped (handshake, no client cert, bad request)

const MaxHeader = 8192

type Reader = object
  buf: array[4096, byte]
  pos, len: int

proc readLine(c: var TlsClient, r: var Reader, line: var string, total: var int) =
  line.setLen 0
  while true:
    if r.pos >= r.len:
      r.len = c.read(r.buf)
      r.pos = 0
    let ch = char(r.buf[r.pos])
    inc r.pos
    inc total
    if total > MaxHeader: raise newException(ValueError, "request header too long")
    if ch == '\n':
      if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
      return
    line.add ch

type ChunkWriter = object
  buf: string

proc flushChunk(c: var TlsClient, w: var ChunkWriter) =
  if w.buf.len > 0:
    c.write(toHex(w.buf.len) & "\r\n" & w.buf & "\r\n")
    w.buf.setLen 0

proc send(c: var TlsClient, w: var ChunkWriter, s: string) =
  w.buf.add s
  if w.buf.len >= 4096: flushChunk(c, w)

proc respond(c: var TlsClient, status: string, body: string) =
  c.write("HTTP/1.1 " & status & "\r\nContent-Type: text/plain\r\nContent-Length: " &
          $body.len & "\r\nConnection: close\r\n\r\n" & body)

const ChunkedHead = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"

proc serveSeries(c: var TlsClient, dir: string, q: Table[string, string]): string =
  ## The keys of the series of one level that hold any time of [from, to], one per line (fields by tab).
  ## Level 0 and no bounds by default. A series that only the coarser levels still hold (its raw files are
  ## gone) is found with `level=1`. Returns the reason when the request is refused, with nothing written.
  var fromS, toS: int64
  var level: int
  try:
    fromS = parseBiggestInt(q.getOrDefault("from", $low(int64)))
    toS = parseBiggestInt(q.getOrDefault("to", $high(int64)))
    level = parseInt(q.getOrDefault("level", "0"))
  except ValueError:
    return "from, to and level must be numbers"
  if level < 0 or level > 9: return "bad level"
  c.write(ChunkedHead)
  var w: ChunkWriter
  for key in seriesKeys(dir, level, fromS, toS):
    c.send(w, key.replace('\x1f', '\t') & "\n")
  c.flushChunk(w)
  c.write("0\r\n\r\n")

proc dash(n: int64): string = (if n <= 0: "-" else: $n)

proc serveEvents(c: var TlsClient, dir: string, q: Table[string, string]): string =
  ## The termination records that overlap [from, to], one per line, fields by tab (docs/read-api.md). Returns
  ## the reason when the request is refused, with nothing written.
  var fromS, toS: int64
  var kind = -1
  try:
    fromS = parseBiggestInt(q.getOrDefault("from", "0"))
    toS = parseBiggestInt(q.getOrDefault("to", $high(int32)))
  except ValueError:
    return "from and to must be numbers"
  let kindName = q.getOrDefault("kind", "")
  if kindName.len > 0:
    kind = KindNames.find(kindName)
    if kind < 0: return "kind is terminated or evicted"
  c.write(ChunkedHead)
  var w: ChunkWriter
  for r in queryEvents(dir, fromS, toS, kind, q.getOrDefault("reason", ""), q.getOrDefault("namespace", "")):
    let fields = [KindNames[r.kind], (if r.reasonName.len > 0: r.reasonName else: "-"),
      (if r.ns.len > 0: r.ns else: "-"), r.pod, (if r.container.len > 0: r.container else: "-"), $r.exitCode,
      $r.firstAt, $r.lastAt, $r.count, $r.missed, $r.restartCount,
      (if r.workingSet < 0: "-" else: $r.workingSet), r.memLimit.dash, r.memRequest.dash,
      (if r.qos == 0: "-" else: QosNames[r.qos]), (if r.node.len > 0: r.node else: "-"), r.uid]
    c.send(w, fields.join("\t") & "\n")
  c.flushChunk(w)
  c.write("0\r\n\r\n")

proc serveRange(c: var TlsClient, dir: string, q: Table[string, string]): string =
  ## The values of one series. Returns the reason when the request is refused, with nothing written; "" when
  ## the answer was written.
  if "key" notin q: return "key is required"
  var fromS, toS: int64
  var level, agg: int
  try:
    fromS = parseBiggestInt(q.getOrDefault("from", "0"))
    toS = parseBiggestInt(q.getOrDefault("to", $high(int64)))
    level = parseInt(q.getOrDefault("level", "0"))
    agg = find(AggNames, q.getOrDefault("agg", "last"))
  except ValueError:
    return "from, to and level must be numbers"
  if level < 0 or level > 9 or agg < 0: return "bad level or agg"
  let key = q["key"].replace('\t', '\x1f')
  c.write(ChunkedHead)
  var w: ChunkWriter
  for (t, val) in history(dir, key, level, agg, fromS, toS):
    c.send(w, $t & " " & $val & "\n")
  c.flushChunk(w)
  c.write("0\r\n\r\n")

proc serveLanes(c: var TlsClient, dir: string, workload: bool, q: Table[string, string]): string =
  ## The lanes of a workload, or of a node. As serveRange: the reason, or "" when the answer was written.
  var lq: LaneQuery
  try:
    lq = LaneQuery(metric: q.getOrDefault("metric", ""),
                   container: q.getOrDefault("container", ""),
                   level: parseInt(q.getOrDefault("level", "0")),
                   agg: find(AggNames, q.getOrDefault("agg", "last")),
                   fromS: parseBiggestInt(q.getOrDefault("from", "0")),
                   toS: parseBiggestInt(q.getOrDefault("to", $high(int64))),
                   grace: parseBiggestInt(q.getOrDefault("grace", "600")))
    if lq.level < 0 or lq.level > 9 or lq.agg < 0 or lq.grace < 0 or
        lq.metric notin Metrics: raise newException(ValueError, "")
    if workload:
      if lq.metric in NodeMetrics: raise newException(ValueError, "")
      for f in ["namespace", "kind", "name"]:
        if q.getOrDefault(f, "").len == 0: raise newException(ValueError, "")
    elif q.getOrDefault("node", "").len == 0: raise newException(ValueError, "")
  except ValueError:
    return "bad or missing parameter"
  c.write(ChunkedHead)
  var w: ChunkWriter
  let cp = addr c
  let wp = addr w
  let emit: LineEmit = proc (line: string) {.gcsafe.} = cp[].send(wp[], line & "\n")
  if workload:
    workloadLines(dir, q["namespace"], q["kind"], q["name"], lq, emit)
  else:
    nodeLines(dir, q["node"], lq, emit)
  c.flushChunk(w)
  c.write("0\r\n\r\n")

proc handle(c: var TlsClient, a: ServerArgs, probeOnly = false) =
  var r: Reader
  var line = ""
  var total = 0
  c.readLine(r, line, total)
  if not c.peerVerified():
    raise newException(ValueError, "client certificate not verified")
  let parts = line.split(' ')
  while true:                       # headers are read and ignored
    var h = ""
    c.readLine(r, h, total)
    if h.len == 0: break
  if parts.len < 3 or parts[0] != "GET":
    c.respond("405 Method Not Allowed", "only GET\n")
    return
  let u = parseUri(parts[1])
  if probeOnly and u.path notin ["/healthz", "/readyz"]:
    c.respond("404 Not Found", "the probe port serves /healthz and /readyz only\n")
    return
  var q = initTable[string, string]()
  for k, v in decodeQuery(u.query): q[k] = v
  case u.path
  of "/v1/repair/units", "/v1/repair/presence", "/v1/repair/fetch":
    var level, first: int64
    var slots: int
    var keys: seq[uint64]
    try:
      level = parseBiggestInt(q.getOrDefault("level", "0"))
      if level != 0: raise newException(ValueError, "")
      if u.path != "/v1/repair/units":
        first = parseBiggestInt(q.getOrDefault("first", ""))
        slots = parseInt(q.getOrDefault("slots", ""))
        if slots < 1 or slots > 1024: raise newException(ValueError, "")
      if u.path == "/v1/repair/fetch":
        for h in q.getOrDefault("keys", "").split(','):
          if h.len != 16: raise newException(ValueError, "")
          keys.add fromHex[uint64](h)
        if keys.len > FetchBatch: raise newException(ValueError, "")
    except ValueError:
      c.respond("400 Bad Request", "bad level, first, slots or keys\n")
      return
    c.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    var w: ChunkWriter
    let cp = addr c
    let wp = addr w
    let emit: EmitProc = proc (line: string) {.gcsafe.} = cp[].send(wp[], line & "\n")
    case u.path
    of "/v1/repair/units": unitLines(a.dir, int(level), emit)
    of "/v1/repair/presence": presenceLines(a.dir, int(level), first, slots, emit)
    else: fetchLines(a.dir, int(level), first, slots, keys, emit)
    c.flushChunk(w)
    c.write("0\r\n\r\n")
  of "/v1/events":
    let e = c.serveEvents(a.dir, q)
    if e.len > 0: c.respond("400 Bad Request", e & "\n")
  of "/v1/events/days", "/v1/events/day":
    var day = -1'i64
    if u.path == "/v1/events/day":
      day = parseDay(q.getOrDefault("day", ""))
      if day < 0:
        c.respond("400 Bad Request", "day is YYYYMMDD\n")
        return
    c.write(ChunkedHead)
    var w: ChunkWriter
    let cp = addr c
    let wp = addr w
    let emit: EmitProc = proc (line: string) {.gcsafe.} = cp[].send(wp[], line & "\n")
    if day < 0: eventDaysLines(a.dir, emit) else: eventDayLines(a.dir, day, emit)
    c.flushChunk(w)
    c.write("0\r\n\r\n")
  of "/v1/workload", "/v1/node":
    let e = c.serveLanes(a.dir, u.path == "/v1/workload", q)
    if e.len > 0: c.respond("400 Bad Request", e & "\n")
  of "/healthz":
    c.respond("200 OK", "ok\n")
  of "/readyz":
    let n = NotReady(readyState.load)
    if n == nrReady: c.respond("200 OK", n.text & "\n")
    else: c.respond("503 Service Unavailable", n.text & "\n")
  of "/v1/series":
    let e = c.serveSeries(a.dir, q)
    if e.len > 0: c.respond("400 Bad Request", e & "\n")
  of "/v1/range":
    let e = c.serveRange(a.dir, q)
    if e.len > 0: c.respond("400 Bad Request", e & "\n")
  else:
    c.respond("404 Not Found", "unknown path\n")

type WorkerArgs = object
  a: ServerArgs
  fd: int            ## the listening socket, shared by the threads that serve it
  probeOnly: bool

proc workerLoop(w: WorkerArgs) {.thread.} =
  ## Takes connections from the shared listening socket one at a time; the kernel gives each new
  ## connection to one of the threads that wait in accept, so a thread busy with a long request
  ## is not given another one while another thread is free.
  let a = w.a
  var tlsConn = newTlsClient(a.caPem, a.certPem, a.keyPem)
  let lsock = newSocket(SocketHandle(w.fd), buffered = false)
  let handshakeMs = if w.probeOnly: 3_000 else: 10_000
  while true:
    var client: Socket
    try:
      lsock.accept(client)
    except OSError:
      continue
    try:
      tlsConn.accept(client, handshakeMs)
      handle(tlsConn, a, w.probeOnly)
      served.atomicInc
    except CatchableError:
      refused.atomicInc
    tlsConn.close()

proc listenOn(bindAddr: string, port: int): Socket =
  result = newSocket()
  result.setSockOpt(OptReuseAddr, true)
  result.bindAddr(Port(port), bindAddr)
  result.listen()

proc spawn(w: WorkerArgs) =
  ## A thread that is never joined: it serves until the process ends.
  let th = create(Thread[WorkerArgs])
  createThread(th[], workerLoop, w)

proc serve*(a: ServerArgs) {.thread.} =
  ## Serves `a.port` with `a.workers` threads (this one is the first), and, when `a.probe` is set, /healthz and
  ## /readyz on 127.0.0.1:`a.probePort` with a thread of its own: a probe never waits behind a long request of
  ## a peer.
  var a = a
  a.workers = max(a.workers, 1)
  let lsock = listenOn(if a.bindAddr.len > 0: a.bindAddr else: "0.0.0.0", a.port)
  if a.probe:
    let psock = listenOn("127.0.0.1", a.probePort)
    GC_ref(psock)      # the descriptor lives as long as the process
    boundProbePort.store(int(psock.getLocalAddr()[1]))
    spawn(WorkerArgs(a: a, fd: int(psock.getFd), probeOnly: true))
  GC_ref(lsock)
  boundPort.store(int(lsock.getLocalAddr()[1]))
  for i in 1 ..< a.workers:
    spawn(WorkerArgs(a: a, fd: int(lsock.getFd), probeOnly: false))
  workerLoop(WorkerArgs(a: a, fd: int(lsock.getFd), probeOnly: false))

# ---------------------------------------------------------------- metrics.k8s.io

type ApiArgs* = object
  ## The listener of the metrics.k8s.io API (metricsapi.nim). It has an
  ## identity of its own: `caPem` is the CA of the aggregator's client
  ## certificate (the cluster's requestheader CA), `certPem` and `keyPem` are
  ## the server certificate the APIService trusts.
  caPem*, certPem*, keyPem*: string
  port*: int                 ## 0 = a free port chosen by the kernel
  bindAddr*: string          ## "" = all IPv4 addresses
  allowedNames*: seq[string] ## common names the client certificate may have; empty = any
  maxAge*: int               ## seconds: a series older than this is left out
  dir*: string               ## the data directory the read group reads
  read*: bool                ## serve the read group (readapi.nim); off = its paths are 404

proc respondJson(c: var TlsClient, status, body: string) =
  c.write("HTTP/1.1 " & status & "\r\nContent-Type: application/json\r\nContent-Length: " &
          $body.len & "\r\nConnection: close\r\n\r\n" & body)

proc handleApi(c: var TlsClient, a: ApiArgs) =
  var r: Reader
  var line = ""
  var total = 0
  c.readLine(r, line, total)
  if not c.peerVerified():
    raise newException(ValueError, "client certificate not verified")
  let parts = line.split(' ')
  while true:
    var h = ""
    c.readLine(r, h, total)
    if h.len == 0: break
  if a.allowedNames.len > 0 and c.peerCommonName() notin a.allowedNames:
    c.respondJson("403 Forbidden", status(403, "Forbidden",
      "the name of the client certificate is not allowed"))
    return
  if parts.len < 3 or parts[0] != "GET":
    c.respondJson("405 Method Not Allowed", status(405, "MethodNotAllowed", "only GET"))
    return
  let u = parseUri(parts[1])
  var q = initTable[string, string]()
  for k, v in decodeQuery(u.query): q[k] = v
  if isReadPath(u.path):
    if not a.read:
      c.respondJson("404 Not Found", status(404, "NotFound", "the read group is not enabled (--api-read)"))
      return
    var err = ""
    case parseReadRoute(u.path)
    of rrGroup: c.respondJson("200 OK", ReadGroupDoc)
    of rrResources: c.respondJson("200 OK", ReadResourcesDoc)
    of rrSeries: err = c.serveSeries(a.dir, q)
    of rrRanges: err = c.serveRange(a.dir, q)
    of rrWorkloads: err = c.serveLanes(a.dir, true, q)
    of rrNodes: err = c.serveLanes(a.dir, false, q)
    of rrEvents: err = c.serveEvents(a.dir, q)
    of rrNone:
      c.respondJson("404 Not Found", status(404, "NotFound", "the server could not find the requested resource"))
    if err.len > 0: c.respondJson("400 Bad Request", status(400, "BadRequest", err))
    return
  let want = parseRoute(u.path)
  case want.route
  of rUnknown:
    c.respondJson("404 Not Found", status(404, "NotFound", "the server could not find the requested resource"))
    return
  of rGroup:
    c.respondJson("200 OK", GroupDoc)
    return
  of rResources:
    c.respondJson("200 OK", ResourcesDoc)
    return
  else: discard
  if q.getOrDefault("fieldSelector", "").len > 0:
    c.respondJson("400 Bad Request", status(400, "BadRequest", "field selectors are not supported"))
    return
  var sel: Selector
  let rawSel = q.getOrDefault("labelSelector", "")
  if rawSel.len > 0:
    if want.route in {rNodes, rNode}:
      c.respondJson("400 Bad Request", status(400, "BadRequest",
        "label selectors on nodes are not supported (ringstore has no node labels)"))
      return
    try:
      sel = parseSelector(rawSel)
    except ValueError as e:
      c.respondJson("400 Bad Request", status(400, "BadRequest", "unable to parse the label selector: " & e.msg))
      return
  var entries: seq[Entry]
  {.cast(gcsafe).}: entries = shared.copyAll()
  var nodes, containers: seq[Use]
  collect(entries, int64(epochTime()), int64(a.maxAge), nodes, containers)
  case want.route
  of rNode:
    for n in nodes:
      if n.node == want.name:
        c.respondJson("200 OK", nodeJson(n).withKind("NodeMetrics"))
        return
    c.respondJson("404 Not Found", status(404, "NotFound",
      "nodemetrics.metrics.k8s.io \"" & want.name & "\" not found"))
  of rPod:
    for p in groupPods(containers):
      if p.ns == want.ns and p.pod == want.name:
        c.respondJson("200 OK", podJson(p).withKind("PodMetrics"))
        return
    c.respondJson("404 Not Found", status(404, "NotFound",
      "podmetrics.metrics.k8s.io \"" & want.name & "\" not found"))
  else:
    c.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    var w: ChunkWriter
    var first = true
    template item(s: string) =
      if not first: c.send(w, ",")
      first = false
      c.send(w, s)
    if want.route == rNodes:
      c.send(w, NodeListHead)
      for n in nodes: item(nodeJson(n))
    else:
      c.send(w, PodListHead)
      var chosen: seq[PodUse]
      for p in groupPods(containers):
        if want.route == rPods or p.ns == want.ns: chosen.add p
      {.cast(gcsafe).}: chosen = shared.selectPods(sel, chosen)
      for p in chosen: item(podJson(p))
    c.send(w, ListTail)
    c.flushChunk(w)
    c.write("0\r\n\r\n")

proc serveApi*(a: ApiArgs) {.thread.} =
  var tlsConn = newTlsClient(a.caPem, a.certPem, a.keyPem)
  let lsock = newSocket()
  lsock.setSockOpt(OptReuseAddr, true)
  lsock.bindAddr(Port(a.port), (if a.bindAddr.len > 0: a.bindAddr else: "0.0.0.0"))
  lsock.listen()
  apiPort.store(int(lsock.getLocalAddr()[1]))
  while true:
    var client: Socket
    try:
      lsock.accept(client)
    except OSError:
      continue
    try:
      tlsConn.accept(client)
      handleApi(tlsConn, a)
      served.atomicInc
    except CatchableError:
      refused.atomicInc
    tlsConn.close()
