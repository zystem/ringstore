## Read API over mutual TLS: a server thread on a free port, clients with a
## good certificate, without one, with one from another CA and with a wrong
## server name. Test keys and certificates are made with `openssl` in a
## temporary directory (testpki.nim). Results: build/t_server.xml (JUnit).

import std/[atomics, net, os, monotimes, streams, strutils, times, unittest, uri]
import ringstore/[events, http, ready, server, store, tls]
import testpki

let junit = newJUnitOutputFormatter(newFileStream("build/t_server.xml", fmWrite))
addOutputFormatter(junit)

let pki = getTempDir() / "ringstore-t-server-pki"
let dataDir = getTempDir() / "ringstore-t-server-data"

proc pem(name: string): string = readFile(pki / name)

removeDir(pki)
createDir(pki)
makeCa(pki, "ca")
makeCa(pki, "otherca")
makeCert(pki, "ca", "node", "ringstore-test")
makeCert(pki, "otherca", "stranger", "ringstore-test")
# a certificate from an intermediate CA: the chain file is the certificate, then the intermediate (as cert-manager writes tls.crt)
makeIntermediate(pki, "ca", "inter")
makeCert(pki, "inter", "chained", "ringstore-test")
writeFile(pki / "chained-chain.pem", readFile(pki / "chained.pem") & readFile(pki / "inter.pem"))

removeDir(dataDir)
const step = 10
const base = 1_000_000'i64 * 2880
var st = newStore(dataDir, 30, defaultLevels(step, 0, 0))
for i in 0 ..< 40:
  st.add("ccpu\x1fn1\x1fns\x1fp\x1fc", base + i, float64(i) + 0.5)
  if (base + i + 1) mod 30 == 0: st.flush()
st.flush()
st.close()
discard addRecords(dataDir, [EventRec(reason: reasonId("Error"), exitCode: 1, ns: "ns", pod: "p", uid: "u1", container: "c",
                                      hour: 1_797_000_000'i64 div 3600, firstAt: 1_797_000_000'i64,
                                      lastAt: 1_797_000_000'i64, count: 1, workingSet: -1)])

var th: Thread[ServerArgs]
createThread(th, serve, ServerArgs(dir: dataDir, caPem: pem("ca.pem"),
                                   certPem: pem("node.pem"), keyPem: pem("node.key"),
                                   port: 0))
while boundPort.load == 0: sleep(10)
let port = boundPort.load

# a second server whose certificate comes from the intermediate CA and that sends the whole chain
boundPort.store(0)
var th2: Thread[ServerArgs]
createThread(th2, serve, ServerArgs(dir: dataDir, caPem: pem("ca.pem"),
                                    certPem: pem("chained-chain.pem"), keyPem: pem("chained.key"),
                                    port: 0))
while boundPort.load == 0: sleep(10)
let portChained = boundPort.load

proc client(caFile, cert, key: string, name = "ringstore-test", at = 0): HttpClient =
  result = HttpClient(host: "127.0.0.1", port: (if at == 0: port else: at), serverName: name)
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
    var cl1 = client("ca.pem", "node.pem", "node.key")
    check cl1.fetch("/v1/series?level=1") == (200, newSeq[string]())
    var clx = client("ca.pem", "node.pem", "node.key")
    check clx.fetch("/v1/series?level=x")[0] == 400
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

  test "a client whose certificate comes from an intermediate CA is accepted when it sends the chain":
    var c = client("ca.pem", "chained-chain.pem", "chained.key")
    check c.fetch("/healthz") == (200, @["ok"])

  test "a client that sends only the certificate of an intermediate CA is refused":
    let before = refused.load
    var c = client("ca.pem", "chained.pem", "chained.key")
    expect HttpError:
      discard c.fetch("/healthz")
    sleep(50)
    check refused.load == before + 1

  test "a server whose certificate comes from an intermediate CA is trusted when it sends the chain":
    var c = client("ca.pem", "chained-chain.pem", "chained.key", at = portChained)
    check c.fetch("/healthz") == (200, @["ok"])
    var c2 = client("ca.pem", "node.pem", "node.key", at = portChained)
    check c2.fetch("/healthz") == (200, @["ok"])

  test "the client refuses a server name the certificate does not carry":
    var c = client("ca.pem", "node.pem", "node.key", name = "someone-else")
    expect HttpError:
      discard c.fetch("/healthz")

  test "a workload and a node read as lanes":
    var c = client("ca.pem", "node.pem", "node.key")
    let (s1, ls) = c.fetch("/v1/workload?namespace=ns&kind=Pod&name=p&metric=ccpu&to=" &
                           $((base + 1) * step))
    check s1 == 200
    check ls == @["lane ns Pod p p c", "piece p n1 " & $(base * step) & " " & $((base + 1) * step),
                  $(base * step) & " 0.5", $((base + 1) * step) & " 1.5"]
    var c2 = client("ca.pem", "node.pem", "node.key")
    let (s2, ls2) = c2.fetch("/v1/node?node=n1&metric=ccpu&container=c&from=" & $((base + 39) * step))
    check s2 == 200
    check ls2 == @["lane ns Pod p p c", "piece p n1 " & $((base + 39) * step) & " " &
                   $((base + 39) * step), $((base + 39) * step) & " 39.5"]

  test "a lane request without its parameters is refused with 400":
    for path in ["/v1/workload?namespace=ns&kind=Pod&metric=ccpu",
                 "/v1/workload?namespace=ns&kind=Pod&name=p&metric=nmem",
                 "/v1/node?metric=ccpu", "/v1/node?node=n1&metric=bogus",
                 "/v1/node?node=n1&metric=ccpu&grace=-1"]:
      var c = client("ca.pem", "node.pem", "node.key")
      check c.fetch(path)[0] == 400

  test "readyz is 200 when ready, else 503 with the reason; healthz stays 200":
    for n in [nrCatchingUp, nrNoRound, nrStale, nrClock]:
      readyState.store(int(n))
      var c = client("ca.pem", "node.pem", "node.key")
      check c.fetch("/readyz") == (503, @[n.text])
      var c2 = client("ca.pem", "node.pem", "node.key")
      check c2.fetch("/healthz") == (200, @["ok"])
    readyState.store(int(nrReady))
    var c = client("ca.pem", "node.pem", "node.key")
    check c.fetch("/readyz") == (200, @["ready"])

  test "the log of terminations, and its days for repair":
    var c = client("ca.pem", "node.pem", "node.key")
    let (s, rows) = c.fetch("/v1/events?reason=Error")
    check s == 200 and rows.len == 1 and rows[0].startsWith("terminated\tError\tns\tp\tc\t1\t")
    var c2 = client("ca.pem", "node.pem", "node.key")
    let (s2, days) = c2.fetch("/v1/events/days")
    check s2 == 200 and days.len == 1 and days[0].startsWith(dayName(1_797_000_000'i64 div 86400) & "\t")
    var c3 = client("ca.pem", "node.pem", "node.key")
    let (s3, day) = c3.fetch("/v1/events/day?day=" & dayName(1_797_000_000'i64 div 86400))
    check s3 == 200 and day.len == 1
    var back: EventRec
    check fromLine(day[0], back) and back.exitCode == 1
    var c4 = client("ca.pem", "node.pem", "node.key")
    check c4.fetch("/v1/events/day?day=nope")[0] == 400
    var c5 = client("ca.pem", "node.pem", "node.key")
    check c5.fetch("/v1/events?kind=bogus")[0] == 400

  test "unknown path and missing key":
    var c = client("ca.pem", "node.pem", "node.key")
    check c.fetch("/nope")[0] == 404
    var c2 = client("ca.pem", "node.pem", "node.key")
    check c2.fetch("/v1/range")[0] == 400

suite "bind address":
  test "a server bound to 127.0.0.2 answers there and not on 127.0.0.1":
    boundPort.store(0)
    var th2: Thread[ServerArgs]
    createThread(th2, serve, ServerArgs(dir: dataDir, caPem: pem("ca.pem"),
                                        certPem: pem("node.pem"), keyPem: pem("node.key"),
                                        port: 0, bindAddr: "127.0.0.2"))
    while boundPort.load == 0: sleep(10)
    let p2 = boundPort.load
    var ok = client("ca.pem", "node.pem", "node.key")
    ok.host = "127.0.0.2"; ok.port = p2
    check ok.fetch("/healthz") == (200, @["ok"])
    var other = client("ca.pem", "node.pem", "node.key")
    other.port = p2
    expect(CatchableError):
      discard other.fetch("/healthz")

  test "a probe port answers while every worker of the replica port is held by a slow client":
    # Three workers, three connections that never finish their handshake (a worker waits up to 10 s for
    # each): the replica port takes no new client, but the probe port still answers at once and serves
    # nothing but /healthz and /readyz. With two held, the third worker serves a normal request.
    boundPort.store(0)
    boundProbePort.store(0)
    var th4: Thread[ServerArgs]
    createThread(th4, serve, ServerArgs(dir: dataDir, caPem: pem("ca.pem"),
                                        certPem: pem("node.pem"), keyPem: pem("node.key"),
                                        port: 0, workers: 3, probe: true, probePort: 0))
    while boundPort.load == 0 or boundProbePort.load == 0: sleep(10)
    let pMain = boundPort.load
    let pProbe = boundProbePort.load
    var held: seq[Socket]
    proc hold() =
      let sk = newSocket()
      sk.connect("127.0.0.1", Port(pMain))
      held.add sk
    hold(); hold()
    sleep(200)          # both workers are now inside accept of the held connections
    var one = client("ca.pem", "node.pem", "node.key", at = pMain)
    let t0 = getMonoTime()
    check one.fetch("/healthz") == (200, @["ok"])
    check (getMonoTime() - t0).inMilliseconds < 2000
    hold()
    sleep(200)
    var pr = client("ca.pem", "node.pem", "node.key", at = pProbe)
    let t1 = getMonoTime()
    let (st, body) = pr.fetch("/readyz")
    check st in [200, 503]
    check body.len == 1
    check (getMonoTime() - t1).inMilliseconds < 2000
    var pr2 = client("ca.pem", "node.pem", "node.key", at = pProbe)
    check pr2.fetch("/v1/series")[0] == 404
    for sk in held: sk.close()

junit.close()
removeDir(pki)
quit(if programResult == 0: 0 else: 1)
