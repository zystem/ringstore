## A minimal HTTP/1.1 GET client over one keep-alive TLS connection. The body
## is handed over line by line through a fixed buffer, so a large response
## never sits in memory whole. Chunked and Content-Length bodies are handled.

import std/strutils
import tls, clock

const ReadBuf = 8192
const MaxLine = 64 * 1024

type
  HttpError* = object of CatchableError
  HttpClient* = object
    tls*: TlsClient
    host*: string
    port*: int
    serverName*: string
    tokenFile*: string  ## a file with a bearer token, read at every request; "" = none
    buf: array[ReadBuf, byte]
    pos, len: int
    requests*: int
    connects*: int
    timeoutMs*: int     ## connect, send and receive timeout; 0 = 10 s
    clock*: ClockRef    ## the Date header of the last response that had one

proc fill(c: var HttpClient) =
  c.len = c.tls.read(c.buf)
  c.pos = 0

proc readByte(c: var HttpClient): char {.inline.} =
  if c.pos >= c.len: c.fill()
  result = char(c.buf[c.pos])
  inc c.pos

proc readLineRaw(c: var HttpClient, line: var string) =
  ## A CRLF- or LF-terminated line without the terminator.
  line.setLen 0
  while true:
    let ch = c.readByte()
    if ch == '\n':
      if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
      return
    if line.len >= MaxLine: raise newException(HttpError, "header line too long")
    line.add ch

proc ensureOpen(c: var HttpClient) =
  if not c.tls.open:
    c.tls.connect(c.host, c.port, c.serverName,
                  if c.timeoutMs > 0: c.timeoutMs else: 10_000)
    c.pos = 0
    c.len = 0
    inc c.connects

proc requestText*(c: HttpClient, path, accept: string): string =
  ## The request as it goes on the wire. With `tokenFile` set, the file is read
  ## for every request (a Pod's token is replaced by the kubelet before it
  ## expires) and sent as a bearer token.
  var auth = ""
  if c.tokenFile.len > 0:
    let token = readFile(c.tokenFile).strip()
    if token.len == 0 or '\n' in token or '\r' in token:
      raise newException(HttpError, "the token file " & c.tokenFile & " holds no single-line token")
    auth = "\r\nAuthorization: Bearer " & token
  "GET " & path & " HTTP/1.1\r\nHost: " & c.serverName & auth &
    "\r\nAccept: " & accept & "\r\nUser-Agent: ringstore/0.0\r\n\r\n"

proc get*(c: var HttpClient, path, accept: string,
          onLine: proc (line: openArray[char]) {.closure.},
          maxLine = 64 * 1024): int =
  ## GET `path`; calls `onLine` for each body line (without the line end).
  ## Returns the HTTP status. Any error closes the connection.
  try:
    c.ensureOpen()
    c.tls.write(c.requestText(path, accept))
    inc c.requests
    var line = newStringOfCap(256)
    c.readLineRaw(line)
    let parts = line.split(' ', 2)
    if parts.len < 2 or not parts[0].startsWith("HTTP/1."):
      raise newException(HttpError, "bad status line")
    result = parseInt(parts[1])
    var chunked = false
    var length = -1
    var closeAfter = false
    while true:
      c.readLineRaw(line)
      when defined(rsDebug): stderr.writeLine "hdr: ", line
      if line.len == 0: break
      let i = line.find(':')
      if i < 0: continue
      let name = line[0 ..< i].strip.toLowerAscii
      let value = line[i + 1 .. ^1].strip
      case name
      of "transfer-encoding": chunked = "chunked" in value.toLowerAscii
      of "content-length": length = parseInt(value)
      of "connection": closeAfter = value.toLowerAscii == "close"
      of "date": c.clock.note(value)
      else: discard
    var body = newStringOfCap(512)
    template feed(chExpr: char) =
      let ch = chExpr     # evaluate the argument once (it reads a byte)
      if ch == '\n':
        if body.len > 0 and body[^1] == '\r': body.setLen(body.len - 1)
        onLine(body.toOpenArray(0, body.len - 1))
        body.setLen 0
      elif body.len < maxLine:
        body.add ch
      else:
        raise newException(HttpError, "body line longer than " & $maxLine)
    if chunked:
      while true:
        c.readLineRaw(line)
        let size = fromHex[int](line.split(';')[0].strip)
        when defined(rsDebug): stderr.writeLine "chunk: '", line, "' = ", size
        if size == 0:
          c.readLineRaw(line)   # trailer end (no trailers expected)
          break
        for _ in 0 ..< size: feed(c.readByte())
        c.readLineRaw(line)     # CRLF after the chunk
    elif length >= 0:
      for _ in 0 ..< length: feed(c.readByte())
    else:
      raise newException(HttpError, "response has neither length nor chunks")
    if body.len > 0: onLine(body.toOpenArray(0, body.len - 1))
    if closeAfter: c.tls.close()
  except CatchableError as e:
    c.tls.close()
    raise newException(HttpError, e.msg)
