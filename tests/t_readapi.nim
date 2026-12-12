## The read API as the aggregated group ringstore.zystem.io (readapi.nim): the routes and the discovery documents,
## and the listener over mutual TLS with the CA of a front proxy, answering what the replica port answers
## (compared line by line with the same data), refusing a client whose name is not allowed, and refusing what is
## wrong with a Status. Test keys and certificates are made with `openssl` (testpki.nim). Results:
## build/t_readapi.xml (JUnit).

import std/[atomics, json, os, streams, strutils, unittest, uri]
import ringstore/[events, http, readapi, server, store, tls]
import testpki

let junit = newJUnitOutputFormatter(newFileStream("build/t_readapi.xml", fmWrite))
addOutputFormatter(junit)

suite "routes":
  test "the paths of the group":
    check parseReadRoute("/apis/ringstore.zystem.io") == rrGroup
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1") == rrResources
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/") == rrResources
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/series") == rrSeries
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/ranges") == rrRanges
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/workloads") == rrWorkloads
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/nodes") == rrNodes
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/events") == rrEvents
    check parseReadRoute("/apis/ringstore.zystem.io/v1alpha1/nodes/n1") == rrNone
    check parseReadRoute("/apis/metrics.k8s.io/v1beta1/nodes") == rrNone
    check parseReadRoute("/v1/series") == rrNone

  test "a path under the group is the group's, found or not":
    check isReadPath("/apis/ringstore.zystem.io")
    check isReadPath("/apis/ringstore.zystem.io/v1alpha1/nodes/n1")
    check isReadPath("/apis/ringstore.zystem.io/v1alpha1")
    check not isReadPath("/apis/ringstore.zystem.io2")
    check not isReadPath("/apis/metrics.k8s.io/v1beta1/nodes")

  test "the discovery documents are JSON and name every resource":
    let g = parseJson(ReadGroupDoc)
    check g["name"].getStr == "ringstore.zystem.io"
    check g["preferredVersion"]["groupVersion"].getStr == "ringstore.zystem.io/v1alpha1"
    let r = parseJson(ReadResourcesDoc)
    var names: seq[string]
    for x in r["resources"]:
      names.add x["name"].getStr
      check x["verbs"].len == 1 and x["verbs"][0].getStr == "list"
      check not x["namespaced"].getBool
    check names == @["series", "ranges", "workloads", "nodes", "events"]

# ---------------------------------------------------------------- the listener

let pki = getTempDir() / "ringstore-t-readapi-pki"
let dataDir = getTempDir() / "ringstore-t-readapi-data"
removeDir(pki)
createDir(pki)
makeCa(pki, "frontca")
makeCa(pki, "otherca")
makeCa(pki, "serverca")
makeCert(pki, "serverca", "apisrv", "ringstore-api")
makeCert(pki, "frontca", "front-proxy-client", "x")
makeCert(pki, "frontca", "someone-else", "x")
makeCert(pki, "otherca", "stranger", "x")

proc pem(name: string): string = readFile(pki / name)

removeDir(dataDir)
const step = 10
const base = 1_000_000'i64 * 2880
var st = newStore(dataDir, 30, defaultLevels(step, 0, 0))
for i in 0 ..< 40:
  st.add("ccpu\x1fn1\x1fns\x1fp\x1fc", base + i, float64(i) + 0.5)
  if (base + i + 1) mod 30 == 0: st.flush()
st.flush()
st.close()

const killedAt = 1_797_000_000'i64
discard addRecords(dataDir, [
  EventRec(reason: reasonId("OOMKilled"), exitCode: 137, ns: "ns", pod: "p", uid: "u1", container: "c", node: "n1",
           hour: killedAt div 3600, firstAt: killedAt, lastAt: killedAt + 60, count: 2, missed: 1, restartCount: 3,
           workingSet: 1000, memLimit: 2000, memRequest: 1500, qos: qosId("Burstable")),
  EventRec(kind: 1, reason: reasonId("Evicted"), ns: "other", pod: "q", uid: "u2", node: "n2",
           hour: killedAt div 3600, firstAt: killedAt + 5, lastAt: killedAt + 5, count: 1, workingSet: -1)])

var th: Thread[ApiArgs]
createThread(th, serveApi, ApiArgs(caPem: pem("frontca.pem"), certPem: pem("apisrv.pem"),
                                   keyPem: pem("apisrv.key"), port: 0, allowedNames: @["front-proxy-client"],
                                   maxAge: 180, dir: dataDir, read: true))
while apiPort.load == 0: sleep(10)

proc client(cert: string): HttpClient =
  result = HttpClient(host: "127.0.0.1", port: apiPort.load, serverName: "ringstore-api")
  result.tls = newTlsClient(pem("serverca.pem"), (if cert.len > 0: pem(cert & ".pem") else: ""),
                            (if cert.len > 0: pem(cert & ".key") else: ""))

proc fetch(c: var HttpClient, path: string): (int, string) =
  var body = ""
  let collect = proc (l: openArray[char]) =
    for ch in l: body.add ch
    body.add '\n'
  let status = c.get(path, "*/*", collect, maxLine = 1 shl 20)
  (status, body.strip(chars = {'\n'}))

const root = "/apis/ringstore.zystem.io/v1alpha1/"

suite "listener":
  test "discovery documents":
    var c = client("front-proxy-client")
    let (s1, b1) = c.fetch("/apis/ringstore.zystem.io")
    check s1 == 200 and parseJson(b1)["kind"].getStr == "APIGroup"
    var c2 = client("front-proxy-client")
    let (s2, b2) = c2.fetch("/apis/ringstore.zystem.io/v1alpha1")
    check s2 == 200 and parseJson(b2)["kind"].getStr == "APIResourceList"

  test "the series, a range, the lanes of a workload and of a node: what the replica port answers":
    var c = client("front-proxy-client")
    check c.fetch(root & "series") == (200, "ccpu\tn1\tns\tp\tc")
    var cs = client("front-proxy-client")
    check cs.fetch(root & "series?level=0&from=0&to=" & $(base * step)) == (200, "ccpu\tn1\tns\tp\tc")
    var cs2 = client("front-proxy-client")
    check cs2.fetch(root & "series?level=1") == (200, "")     # nothing is sealed in this store
    var cs3 = client("front-proxy-client")
    check cs3.fetch(root & "series?from=" & $((base + 1000) * step)) == (200, "")
    let fromS = (base + 5) * step
    let toS = (base + 7) * step
    var c2 = client("front-proxy-client")
    let (s2, rows) = c2.fetch(root & "ranges?key=" & encodeUrl("ccpu\tn1\tns\tp\tc") & "&from=" & $fromS & "&to=" & $toS)
    check s2 == 200
    check rows.splitLines == @[$fromS & " 5.5", $(fromS + step) & " 6.5", $toS & " 7.5"]
    var c3 = client("front-proxy-client")
    let (s3, ls) = c3.fetch(root & "workloads?namespace=ns&kind=Pod&name=p&metric=ccpu&to=" & $((base + 1) * step))
    check s3 == 200
    check ls.splitLines == @["lane ns Pod p p c", "piece p n1 " & $(base * step) & " " & $((base + 1) * step),
                             $(base * step) & " 0.5", $((base + 1) * step) & " 1.5"]
    var c4 = client("front-proxy-client")
    let (s4, ls4) = c4.fetch(root & "nodes?node=n1&metric=ccpu&container=c&from=" & $((base + 39) * step))
    check s4 == 200
    check ls4.splitLines == @["lane ns Pod p p c", "piece p n1 " & $((base + 39) * step) & " " &
                              $((base + 39) * step), $((base + 39) * step) & " 39.5"]

  test "the log of terminations, with its filters":
    var c = client("front-proxy-client")
    let (s, b) = c.fetch(root & "events")
    check s == 200
    let rows = b.splitLines
    check rows.len == 2
    check rows[1] == "terminated\tOOMKilled\tns\tp\tc\t137\t" & $killedAt & "\t" & $(killedAt + 60) &
      "\t2\t1\t3\t1000\t2000\t1500\tBurstable\tn1\tu1"
    check rows[0] == "evicted\tEvicted\tother\tq\t-\t0\t" & $(killedAt + 5) & "\t" & $(killedAt + 5) &
      "\t1\t0\t0\t-\t-\t-\t-\tn2\tu2"
    var c2 = client("front-proxy-client")
    check c2.fetch(root & "events?kind=evicted")[1].splitLines.len == 1
    var c3 = client("front-proxy-client")
    check c3.fetch(root & "events?reason=OOMKilled&namespace=ns")[1].startsWith("terminated\tOOMKilled")   # oldest first: the eviction came first
    var c4 = client("front-proxy-client")
    check c4.fetch(root & "events?from=" & $(killedAt + 100)) == (200, "")
    var c5 = client("front-proxy-client")
    let (s5, b5) = c5.fetch(root & "events?kind=bogus")
    check s5 == 400 and parseJson(b5)["message"].getStr == "kind is terminated or evicted"

  test "a wrong request is a Status 400 with the reason":
    for (path, reason) in [("ranges", "key is required"),
                           ("ranges?key=x&from=abc", "from, to and level must be numbers"),
                           ("ranges?key=x&agg=bogus", "bad level or agg"),
                           ("series?level=abc", "from, to and level must be numbers"),
                           ("series?level=10", "bad level"),
                           ("workloads?namespace=ns&kind=Pod&metric=ccpu", "bad or missing parameter"),
                           ("nodes?metric=ccpu", "bad or missing parameter")]:
      var c = client("front-proxy-client")
      let (s, b) = c.fetch(root & path)
      check s == 400
      let j = parseJson(b)
      check j["kind"].getStr == "Status" and j["code"].getInt == 400 and j["message"].getStr == reason

  test "a path of the group that does not exist is a Status 404":
    var c = client("front-proxy-client")
    let (s, b) = c.fetch(root & "nodes/n1")
    check s == 404 and parseJson(b)["reason"].getStr == "NotFound"

  test "a client whose name is not allowed gets 403, one from another CA or with none is refused":
    var c = client("someone-else")
    let (s, b) = c.fetch(root & "series")
    check s == 403 and parseJson(b)["reason"].getStr == "Forbidden"
    let before = refused.load
    for cert in ["stranger", ""]:
      var c2 = client(cert)
      expect HttpError:
        discard c2.fetch(root & "series")
    sleep(50)
    check refused.load == before + 2

junit.close()
quit(if programResult == 0: 0 else: 1)
