## Read API over mutual TLS, served from a thread of its own. It reads only
## files of the data directory (window files and sealed segments, written once
## and renamed into place), so it shares no memory with the scraping loop.
## One connection at a time; HTTP/1.1, one request per connection.
##
##   GET /healthz                               ok
##   GET /v1/series                             one key per line, fields by tab
##   GET /v1/range?key=K&from=UNIX&to=UNIX[&level=N][&agg=last|min|max|avg]
##                                              "<unix seconds> <value>" lines
##   GET /v1/repair/spans?level=0               } replica repair, see repair.nim
##   GET /v1/repair/presence?level=0&span=S     }
##   GET /v1/repair/fetch?level=0&span=S&keys=H,H,...
##
## The client must present a certificate from the CA given to the server.

import std/[atomics, net, strutils, tables, uri]
import tls, store, repair

type ServerArgs* = object
  dir*: string
  caPem*, certPem*, keyPem*: string
  port*: int          ## 0 = a free port chosen by the kernel

var boundPort*: Atomic[int]     ## the port in use, once listening (tests read it)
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

proc handle(c: var TlsClient, a: ServerArgs) =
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
  var q = initTable[string, string]()
  for k, v in decodeQuery(u.query): q[k] = v
  case u.path
  of "/v1/repair/spans", "/v1/repair/presence", "/v1/repair/fetch":
    var level, span: int64
    var keys: seq[uint64]
    try:
      level = parseBiggestInt(q.getOrDefault("level", "0"))
      if level != 0: raise newException(ValueError, "")
      if u.path != "/v1/repair/spans":
        span = parseBiggestInt(q.getOrDefault("span", ""))
      if u.path == "/v1/repair/fetch":
        for h in q.getOrDefault("keys", "").split(','):
          if h.len != 16: raise newException(ValueError, "")
          keys.add fromHex[uint64](h)
        if keys.len > FetchBatch: raise newException(ValueError, "")
    except ValueError:
      c.respond("400 Bad Request", "bad level, span or keys\n")
      return
    c.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    var w: ChunkWriter
    let cp = addr c
    let wp = addr w
    let emit: EmitProc = proc (line: string) {.gcsafe.} = cp[].send(wp[], line & "\n")
    case u.path
    of "/v1/repair/spans": spanLines(a.dir, int(level), emit)
    of "/v1/repair/presence": presenceLines(a.dir, int(level), span, emit)
    else: fetchLines(a.dir, int(level), span, keys, emit)
    c.flushChunk(w)
    c.write("0\r\n\r\n")
  of "/healthz":
    c.respond("200 OK", "ok\n")
  of "/v1/series":
    c.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    var w: ChunkWriter
    for id, key in keyNames(a.dir):
      c.send(w, key.replace('\x1f', '\t') & "\n")
    c.flushChunk(w)
    c.write("0\r\n\r\n")
  of "/v1/range":
    if "key" notin q:
      c.respond("400 Bad Request", "key is required\n")
      return
    let key = q["key"].replace('\t', '\x1f')
    let fromS = parseBiggestInt(q.getOrDefault("from", "0"))
    let toS = parseBiggestInt(q.getOrDefault("to", $high(int64)))
    let level = parseInt(q.getOrDefault("level", "0"))
    let agg = find(AggNames, q.getOrDefault("agg", "last"))
    if level < 0 or level > 9 or agg < 0:
      c.respond("400 Bad Request", "bad level or agg\n")
      return
    c.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    var w: ChunkWriter
    for (t, val) in history(a.dir, key, level, agg):
      if t >= fromS and t <= toS:
        c.send(w, $t & " " & $val & "\n")
    c.flushChunk(w)
    c.write("0\r\n\r\n")
  else:
    c.respond("404 Not Found", "unknown path\n")

proc serve*(a: ServerArgs) {.thread.} =
  var tlsConn = newTlsClient(a.caPem, a.certPem, a.keyPem)
  let lsock = newSocket()
  lsock.setSockOpt(OptReuseAddr, true)
  lsock.bindAddr(Port(a.port))
  lsock.listen()
  boundPort.store(int(lsock.getLocalAddr()[1]))
  while true:
    var client: Socket
    try:
      lsock.accept(client)
    except OSError:
      continue
    try:
      tlsConn.accept(client)
      handle(tlsConn, a)
      served.atomicInc
    except CatchableError:
      refused.atomicInc
    tlsConn.close()
