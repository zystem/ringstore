## Read API over mutual TLS: a server thread on a free port, clients with a
## good certificate, without one, with one from another CA and with a wrong
## server name. Test keys and certificates are made with `openssl` in a
## temporary directory. Results: build/t_server.xml (JUnit).

import std/[atomics, os, osproc, streams, strutils, unittest, uri]
import ringstore/[http, server, store, tls]

let junit = newJUnitOutputFormatter(newFileStream("build/t_server.xml", fmWrite))
addOutputFormatter(junit)

let pki = getTempDir() / "ringstore-t-server-pki"
let dataDir = getTempDir() / "ringstore-t-server-data"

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

removeDir(pki)
createDir(pki)
makeCa("ca")
makeCa("otherca")
makeCert("ca", "node", "ringstore-test")
makeCert("otherca", "stranger", "ringstore-test")

removeDir(dataDir)
const step = 10
const base = 1_000_000'i64 * 2880
var st = newStore(dataDir, 30, defaultLevels(step, 0, 0))
for i in 0 ..< 40:
  st.add("ccpu\x1fn1\x1fns\x1fp\x1fc", base + i, float64(i) + 0.5)
  if (base + i + 1) mod 30 == 0: st.flush()
st.flush()
st.close()

var th: Thread[ServerArgs]
createThread(th, serve, ServerArgs(dir: dataDir, caPem: pem("ca.pem"),
                                   certPem: pem("node.pem"), keyPem: pem("node.key"),
                                   port: 0))
while boundPort.load == 0: sleep(10)
let port = boundPort.load

proc client(caFile, cert, key: string, name = "ringstore-test"): HttpClient =
  result = HttpClient(host: "127.0.0.1", port: port, serverName: name)
  result.tls = newTlsClient(pem(caFile), (if cert.len > 0: pem(cert) else: ""),
                            (if key.len > 0: pem(key) else: ""))

proc fetch(c: var HttpClient, path: string): (int, seq[string]) =
  var lines: seq[string]
  let collect = proc (l: openArray[char]) =
    var s = newString(l.len)
    for i, ch in l: s[i] = ch
    lines.add s
  let status = c.get(path, "text/plain", collect)
  (status, lines)

suite "server":
  test "a client with a certificate from our CA reads health, series and a range":
    var c = client("ca.pem", "node.pem", "node.key")
    check c.fetch("/healthz") == (200, @["ok"])
    var c2 = client("ca.pem", "node.pem", "node.key")
    let (s2, series) = c2.fetch("/v1/series")
    check s2 == 200
    check series == @["ccpu\tn1\tns\tp\tc"]
    var c3 = client("ca.pem", "node.pem", "node.key")
    let fromS = (base + 5) * step
    let toS = (base + 7) * step
    let (s3, rows) = c3.fetch("/v1/range?key=" & encodeUrl("ccpu\tn1\tns\tp\tc") &
                              "&from=" & $fromS & "&to=" & $toS)
    check s3 == 200
    check rows == @[$fromS & " 5.5", $(fromS + step) & " 6.5", $toS & " 7.5"]

  test "a client without a certificate is refused":
    let before = refused.load
    var c = client("ca.pem", "", "")
    expect HttpError:
      discard c.fetch("/healthz")
    sleep(50)
    check refused.load == before + 1

  test "a client with a certificate from another CA is refused":
    let before = refused.load
    var c = client("ca.pem", "stranger.pem", "stranger.key")
    expect HttpError:
      discard c.fetch("/healthz")
    sleep(50)
    check refused.load == before + 1

  test "the client refuses a server name the certificate does not carry":
    var c = client("ca.pem", "node.pem", "node.key", name = "someone-else")
    expect HttpError:
      discard c.fetch("/healthz")

  test "unknown path and missing key":
    var c = client("ca.pem", "node.pem", "node.key")
    check c.fetch("/nope")[0] == 404
    var c2 = client("ca.pem", "node.pem", "node.key")
    check c2.fetch("/v1/range")[0] == 400

junit.close()
removeDir(pki)
quit(if programResult == 0: 0 else: 1)
