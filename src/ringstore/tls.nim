## One blocking TLS connection, client or server (BearSSL from the zystem
## fork, TLS 1.2 and 1.3), with a fixed memory footprint: see rstls.c. A
## server connection requires a client certificate from the same CA.

import std/[base64, net, os, posix, strutils]
import bearssl/abi/[bearssl_ssl, bearssl_x509, bearssl_ec, bearssl_rsa,
                    bearssl_hash, bearssl_rand]

{.compile: currentSourcePath.parentDir / "rstls.c".}

type RsTls = distinct pointer

{.push importc, cdecl, raises: [].}
proc rs_tls_new(): RsTls
proc rs_tls_size(): csize_t
proc rs_tls_error(t: RsTls): cstring
proc rs_tls_set_ca(t: RsTls; der: ptr byte; len: csize_t): cint
proc rs_tls_set_identity(t: RsTls; cert: ptr byte; certLen: csize_t;
                         key: ptr byte; keyLen: csize_t): cint
proc rs_tls_add_chain(t: RsTls; cert: ptr byte; certLen: csize_t): cint
proc rs_tls_start(t: RsTls; fd: cint; serverName: cstring): cint
proc rs_tls_accept(t: RsTls; fd: cint): cint
proc rs_tls_peer_verified(t: RsTls): cint
proc rs_tls_peer_cn(t: RsTls; outp: cstring; cap: csize_t): cint
proc rs_tls_last_error(t: RsTls): cint
proc rs_tls_version(t: RsTls): cuint
proc rs_tls_write(t: RsTls; buf: ptr byte; len: csize_t): cint
proc rs_tls_read(t: RsTls; buf: ptr byte; cap: csize_t): cint
proc rs_tls_close(t: RsTls)
proc rs_tls_free(t: RsTls)
{.pop.}

type
  TlsError* = object of CatchableError
  TlsClient* = object
    raw: RsTls
    sock: Socket
    open*: bool

proc pemToDer*(pem: string, label: string): string =
  ## The first PEM block whose label contains `label` (for example
  ## "CERTIFICATE" or "PRIVATE KEY"), decoded.
  var inside = false
  var b64 = ""
  for line in pem.splitLines:
    let l = line.strip
    if l.startsWith("-----BEGIN ") and label in l:
      inside = true
    elif inside and l.startsWith("-----END "):
      return decode(b64)
    elif inside:
      b64.add l
  raise newException(TlsError, "no PEM block with label " & label)

proc pemBlocks*(pem: string, label: string): seq[string] =
  ## Every PEM block whose label contains `label`, decoded, in file order.
  var inside = false
  var b64 = ""
  for line in pem.splitLines:
    let l = line.strip
    if l.startsWith("-----BEGIN ") and label in l:
      inside = true
      b64 = ""
    elif inside and l.startsWith("-----END "):
      result.add decode(b64)
      inside = false
    elif inside:
      b64.add l

proc fixedBytes*(): int = int(rs_tls_size())
  ## Bytes held by the TLS state (allocated once).

proc newTlsClient*(caPem, certPem, keyPem: string): TlsClient =
  result.raw = rs_tls_new()
  if pointer(result.raw) == nil: raise newException(TlsError, "out of memory")
  let ca = pemToDer(caPem, "CERTIFICATE")
  if rs_tls_set_ca(result.raw, cast[ptr byte](ca[0].unsafeAddr), csize_t(ca.len)) != 0:
    raise newException(TlsError, $rs_tls_error(result.raw))
  if certPem.len > 0:
    ## The first certificate is ours; the ones after it (an intermediate CA, as a Secret of cert-manager
    ## has them) are sent with it, so that the other side can build the chain to its trust anchor.
    let certs = pemBlocks(certPem, "CERTIFICATE")
    if certs.len == 0: raise newException(TlsError, "no PEM block with label CERTIFICATE")
    let key = pemToDer(keyPem, "PRIVATE KEY")
    if rs_tls_set_identity(result.raw, cast[ptr byte](certs[0][0].unsafeAddr), csize_t(certs[0].len),
                           cast[ptr byte](key[0].unsafeAddr), csize_t(key.len)) != 0:
      raise newException(TlsError, $rs_tls_error(result.raw))
    for i in 1 ..< certs.len:
      if rs_tls_add_chain(result.raw, cast[ptr byte](certs[i][0].unsafeAddr), csize_t(certs[i].len)) != 0:
        raise newException(TlsError, $rs_tls_error(result.raw))

proc close*(c: var TlsClient) =
  if c.open:
    rs_tls_close(c.raw)
    c.sock.close()
    c.open = false

proc `=copy`(dest: var TlsClient, src: TlsClient) {.error: "a TlsClient owns its TLS state and is not copied".}

proc `=destroy`(c: TlsClient) =
  ## Closes a session that is still open and frees the TLS state (found by LeakSanitizer: it was never freed).
  if pointer(c.raw) != nil:
    if c.open:
      rs_tls_close(c.raw)
      try: c.sock.close()
      except CatchableError: discard
    rs_tls_free(c.raw)
  `=destroy`(c.sock)         # a custom destructor leaves the fields to us

proc connect*(c: var TlsClient, host: string, port: int, serverName: string,
              timeoutMs = 10_000) =
  c.close()
  c.sock = newSocket()
  var tv = Timeval(tv_sec: posix.Time(timeoutMs div 1000),
                   tv_usec: Suseconds((timeoutMs mod 1000) * 1000))
  for opt in [SO_RCVTIMEO, SO_SNDTIMEO]:
    if setsockopt(c.sock.getFd, SOL_SOCKET, opt, tv.addr, SockLen(sizeof(tv))) != 0:
      raise newException(TlsError, "setsockopt failed")
  c.sock.connect(host, Port(port))
  if rs_tls_start(c.raw, cint(c.sock.getFd), serverName.cstring) != 0:
    raise newException(TlsError, $rs_tls_error(c.raw))
  c.open = true

proc accept*(c: var TlsClient, sock: Socket, timeoutMs = 10_000) =
  ## Server side of a connection that `sock` (accepted) carries.
  c.close()
  c.sock = sock
  var tv = Timeval(tv_sec: posix.Time(timeoutMs div 1000),
                   tv_usec: Suseconds((timeoutMs mod 1000) * 1000))
  for opt in [SO_RCVTIMEO, SO_SNDTIMEO]:
    discard setsockopt(c.sock.getFd, SOL_SOCKET, opt, tv.addr, SockLen(sizeof(tv)))
  if rs_tls_accept(c.raw, cint(c.sock.getFd)) != 0:
    c.sock.close()
    raise newException(TlsError, $rs_tls_error(c.raw))
  c.open = true

proc peerVerified*(c: TlsClient): bool =
  ## Server side, after the first read: the client presented a certificate
  ## that chains to our CA.
  rs_tls_peer_verified(c.raw) == 1

proc peerCommonName*(c: TlsClient): string =
  ## Server side, after `peerVerified`: the common name (CN) of the client
  ## certificate; "" when it has none.
  var buf = newString(64)
  let n = rs_tls_peer_cn(c.raw, buf.cstring, csize_t(buf.len))
  if n < 0: return ""
  buf.setLen n
  buf

proc version*(c: TlsClient): string =
  case rs_tls_version(c.raw)
  of 0x0304: "TLS1.3"
  of 0x0303: "TLS1.2"
  else: "TLS?"

proc write*(c: var TlsClient, data: string) =
  if rs_tls_write(c.raw, cast[ptr byte](data[0].unsafeAddr), csize_t(data.len)) != 0:
    let e = rs_tls_last_error(c.raw)
    c.close()
    raise newException(TlsError, "TLS write failed, BearSSL error " & $e)

proc read*(c: var TlsClient, buf: var openArray[byte]): int =
  ## Bytes read (> 0); raises on error or close.
  let n = rs_tls_read(c.raw, buf[0].addr, csize_t(buf.len))
  if n <= 0:
    let e = rs_tls_last_error(c.raw)
    c.close()
    raise newException(TlsError, "TLS read failed or closed, BearSSL error " & $e)
  n
