## The metrics.k8s.io API: the answers built from a snapshot (rates, memory,
## what is left out), and the listener over mutual TLS with the CA of a
## front proxy and a list of allowed client names. Test keys and
## certificates are made with `openssl` (testpki.nim). The JSON is parsed,
## not matched as text. Results: build/t_metricsapi.xml (JUnit).

import std/[atomics, json, os, streams, strutils, tables, times, unittest, uri]
import ringstore/[http, metricsapi, server, snapshot, tls]
import testpki

let junit = newJUnitOutputFormatter(newFileStream("build/t_metricsapi.xml", fmWrite))
addOutputFormatter(junit)

let nowS = int64(epochTime())
let t1 = (nowS - 5) * 1000            # the last value, milliseconds
let t0 = t1 - 10_000                  # the value before it, 10 s earlier

proc k(kind, node, ns, pod, container: string): string =
  kind & "\x1f" & node & "\x1f" & ns & "\x1f" & pod & "\x1f" & container

suite "answers":
  test "CPU is a rate over the last two values, memory the last one; the pod is its containers":
    var s: Snapshot
    s.init()
    s.record(k("ncpu", "n1", "", "", ""), t0, 100.0)
    s.record(k("ncpu", "n1", "", "", ""), t1, 101.0)           # 1 s in 10 s: 100m
    s.record(k("nmem", "n1", "", "", ""), t1, 4096000.0)
    for (c, cpuA, cpuB) in [("a", 5.0, 5.5), ("b", 1.0, 1.0)]:
      s.record(k("ccpu", "n1", "ns", "p", c), t0, cpuA)
      s.record(k("ccpu", "n1", "ns", "p", c), t1, cpuB)
      s.record(k("cmem", "n1", "ns", "p", c), t1, 1048576.0)
    s.record(k("pcpu", "n1", "ns", "p", ""), t1, 1.0)          # the pod series are not kept
    check s.len == 6
    var nodes, containers: seq[Use]
    collect(s.copyAll, nowS, 180, nodes, containers)
    check nodes.len == 1 and containers.len == 2
    let n = parseJson(nodeJson(nodes[0]).withKind("NodeMetrics"))
    check n["kind"].getStr == "NodeMetrics" and n["apiVersion"].getStr == "metrics.k8s.io/v1beta1"
    check n["metadata"]["name"].getStr == "n1"
    check n["usage"]["cpu"].getStr == "100000000n"
    check n["usage"]["memory"].getStr == "4000Ki"
    check n["window"].getStr == "10s"
    check n["timestamp"].getStr == stamp(t1 div 1000)
    let pods = groupPods(containers)
    check pods.len == 1
    let p = parseJson(podJson(pods[0]))
    check p["metadata"]["namespace"].getStr == "ns" and p["metadata"]["name"].getStr == "p"
    check p["containers"].len == 2
    check p["containers"][0]["name"].getStr == "a"
    check p["containers"][0]["usage"]["cpu"].getStr == "50000000n"
    check p["containers"][1]["usage"]["cpu"].getStr == "0n"
    check p["containers"][1]["usage"]["memory"].getStr == "1024Ki"

  test "what has no rate, no memory or is too old is left out":
    var s: Snapshot
    s.init()
    s.record(k("ccpu", "n1", "ns", "one", "c"), t1, 5.0)                   # one value only
    s.record(k("cmem", "n1", "ns", "one", "c"), t1, 1000.0)
    s.record(k("ccpu", "n1", "ns", "back", "c"), t0, 9.0)              # the counter went back
    s.record(k("ccpu", "n1", "ns", "back", "c"), t1, 1.0)
    s.record(k("cmem", "n1", "ns", "back", "c"), t1, 1000.0)
    s.record(k("ccpu", "n1", "ns", "nomem", "c"), t0, 1.0)             # no memory
    s.record(k("ccpu", "n1", "ns", "nomem", "c"), t1, 2.0)
    s.record(k("ccpu", "n1", "ns", "old", "c"), t1 - 1_000_000, 1.0)             # 17 minutes ago
    s.record(k("ccpu", "n1", "ns", "old", "c"), t1 - 990_000, 2.0)
    s.record(k("cmem", "n1", "ns", "old", "c"), t1 - 990_000, 1000.0)
    s.record(k("ccpu", "n1", "ns", "good", "c"), t0, 1.0)
    s.record(k("ccpu", "n1", "ns", "good", "c"), t1, 2.0)
    s.record(k("cmem", "n1", "ns", "good", "c"), t1, 1000.0)
    var nodes, containers: seq[Use]
    collect(s.copyAll, nowS, 180, nodes, containers)
    check nodes.len == 0
    check containers.len == 1 and containers[0].pod == "good"

  test "a newer time pushes the last value back; the same or an older time changes nothing":
    var s: Snapshot
    s.init()
    let key = k("ccpu", "n1", "ns", "p", "c")
    s.record(key, 100_000, 1.0)
    s.record(key, 110_000, 2.0)
    s.record(key, 110_000, 2.5)         # the kubelet's number did not change: same time, nothing happens
    s.record(key, 99_000, 7.0)
    let e = s.copyAll[0]
    check (e.prevTs, e.prevValue, e.ts, e.value) == (100_000'i64, 1.0, 110_000'i64, 2.0)
    s.prune(120_000)
    check s.len == 0

  test "the window is the time between the two values the kubelet gave":
    var s: Snapshot
    s.init()
    s.record(k("ncpu", "n1", "", "", ""), t1 - 15_500, 10.0)
    s.record(k("ncpu", "n1", "", "", ""), t1, 11.55)                  # 1.55 core-seconds in 15.5 s: 100m
    s.record(k("nmem", "n1", "", "", ""), t1, 1024.0)
    var nodes, containers: seq[Use]
    collect(s.copyAll, nowS, 180, nodes, containers)
    let n = parseJson(nodeJson(nodes[0]))
    check n["window"].getStr == "15.5s" and n["usage"]["cpu"].getStr == "100000000n"

  test "the paths":
    check parseRoute("/apis/metrics.k8s.io/v1beta1").route == rResources
    check parseRoute("/apis/metrics.k8s.io").route == rGroup
    check parseRoute("/apis/metrics.k8s.io/v1beta1/nodes").route == rNodes
    check parseRoute("/apis/metrics.k8s.io/v1beta1/nodes/n1") == Parsed(route: rNode, name: "n1")
    check parseRoute("/apis/metrics.k8s.io/v1beta1/pods").route == rPods
    check parseRoute("/apis/metrics.k8s.io/v1beta1/namespaces/ns/pods") == Parsed(route: rNsPods, ns: "ns")
    check parseRoute("/apis/metrics.k8s.io/v1beta1/namespaces/ns/pods/p") == Parsed(route: rPod, ns: "ns", name: "p")
    check parseRoute("/apis/metrics.k8s.io/v1beta1/namespaces/ns").route == rUnknown
    check parseRoute("/apis/other.k8s.io/v1/nodes").route == rUnknown
    check parseRoute("/v1/series").route == rUnknown

# ---------------------------------------------------------------- the listener

let pki = getTempDir() / "ringstore-t-metricsapi-pki"
removeDir(pki)
createDir(pki)
makeCa(pki, "frontca")                              # the requestheader CA
makeCa(pki, "otherca")
makeCa(pki, "serverca")                             # signs the server certificate, trusted by the APIService
makeCert(pki, "serverca", "apisrv", "ringstore-api")
makeCert(pki, "frontca", "front-proxy-client", "x")
makeCert(pki, "frontca", "someone-else", "x")
makeCert(pki, "otherca", "stranger", "x")

proc pem(name: string): string = readFile(pki / name)

init(shared)
shared.record(k("ncpu", "n1", "", "", ""), t0, 100.0)
shared.record(k("ncpu", "n1", "", "", ""), t1, 101.0)
shared.record(k("nmem", "n1", "", "", ""), t1, 4096000.0)
for (ns, pod) in [("a", "p1"), ("b", "p2"), ("b", "p3"), ("c", "p4")]:   # p4 is in no listing
  shared.record(k("ccpu", "n1", ns, pod, "c"), t0, 1.0)
  shared.record(k("ccpu", "n1", ns, pod, "c"), t1, 1.5)
  shared.record(k("cmem", "n1", ns, pod, "c"), t1, 2048000.0)

shared.setLabels({"a\x1fp1": "app=web\n", "b\x1fp2": "app=web\ntier=x\n", "b\x1fp3": "app=db\n"}.toTable)

var th: Thread[ApiArgs]
createThread(th, serveApi, ApiArgs(caPem: pem("frontca.pem"), certPem: pem("apisrv.pem"),
                                   keyPem: pem("apisrv.key"), port: 0, allowedNames: @["front-proxy-client"],
                                   maxAge: 180))
while apiPort.load == 0: sleep(10)

proc client(trust, cert: string, name = "ringstore-api"): HttpClient =
  ## `trust` is the CA that signed the server certificate.
  result = HttpClient(host: "127.0.0.1", port: apiPort.load, serverName: name)
  result.tls = newTlsClient(pem(trust), (if cert.len > 0: pem(cert & ".pem") else: ""),
                            (if cert.len > 0: pem(cert & ".key") else: ""))

proc ask(c: var HttpClient, path: string): (int, JsonNode) =
  var body = ""
  let collect = proc (l: openArray[char]) =
    for ch in l: body.add ch
  let status = c.get(path, "application/json", collect, maxLine = 1 shl 20)
  (status, parseJson(body))

suite "listener":
  test "the front proxy reads the discovery documents":
    var c = client("serverca.pem", "front-proxy-client")
    let (s1, j1) = c.ask("/apis/metrics.k8s.io/v1beta1")
    check s1 == 200 and j1["kind"].getStr == "APIResourceList"
    check j1["resources"][0]["name"].getStr == "nodes" and j1["resources"][1]["namespaced"].getBool
    var c2 = client("serverca.pem", "front-proxy-client")
    let (s2, j2) = c2.ask("/apis/metrics.k8s.io")
    check s2 == 200 and j2["preferredVersion"]["groupVersion"].getStr == "metrics.k8s.io/v1beta1"

  test "the read group is off unless asked for: its paths are a Status 404 (--api-read)":
    var c = client("serverca.pem", "front-proxy-client")
    let (s, j) = c.ask("/apis/ringstore.zystem.io/v1alpha1/series")
    check s == 404 and j["kind"].getStr == "Status" and "--api-read" in j["message"].getStr

  test "nodes and pods, listed and one by one":
    var c = client("serverca.pem", "front-proxy-client")
    let (s1, nodes) = c.ask("/apis/metrics.k8s.io/v1beta1/nodes")
    check s1 == 200 and nodes["kind"].getStr == "NodeMetricsList"
    check nodes["items"].len == 1 and nodes["items"][0]["usage"]["cpu"].getStr == "100000000n"
    var c2 = client("serverca.pem", "front-proxy-client")
    let (s2, pods) = c2.ask("/apis/metrics.k8s.io/v1beta1/pods")
    check s2 == 200 and pods["kind"].getStr == "PodMetricsList" and pods["items"].len == 4
    var c3 = client("serverca.pem", "front-proxy-client")
    let (s3, inB) = c3.ask("/apis/metrics.k8s.io/v1beta1/namespaces/b/pods")
    check s3 == 200 and inB["items"].len == 2
    check inB["items"][0]["metadata"]["name"].getStr == "p2"
    check inB["items"][0]["containers"][0]["usage"]["cpu"].getStr == "50000000n"
    var c4 = client("serverca.pem", "front-proxy-client")
    let (s4, one) = c4.ask("/apis/metrics.k8s.io/v1beta1/namespaces/b/pods/p3")
    check s4 == 200 and one["kind"].getStr == "PodMetrics" and one["metadata"]["name"].getStr == "p3"
    var c5 = client("serverca.pem", "front-proxy-client")
    let (s5, nd) = c5.ask("/apis/metrics.k8s.io/v1beta1/nodes/n1")
    check s5 == 200 and nd["kind"].getStr == "NodeMetrics"

  test "what is not there is a Status 404; a selector is a Status 400; a body is never HTML":
    var c = client("serverca.pem", "front-proxy-client")
    let (s1, j1) = c.ask("/apis/metrics.k8s.io/v1beta1/namespaces/b/pods/nope")
    check s1 == 404 and j1["kind"].getStr == "Status" and j1["reason"].getStr == "NotFound"
    var c2 = client("serverca.pem", "front-proxy-client")
    let (s2, j2) = c2.ask("/apis/metrics.k8s.io/v1beta1/nodes/nope")
    check s2 == 404 and j2["code"].getInt == 404
    var c3 = client("serverca.pem", "front-proxy-client")
    let (s3, j3) = c3.ask("/apis/metrics.k8s.io/v1beta1/pods?labelSelector=" & encodeUrl("app=web,!"))
    check s3 == 400 and j3["reason"].getStr == "BadRequest" and "unable to parse" in j3["message"].getStr
    var c5 = client("serverca.pem", "front-proxy-client")
    let (s5, j5) = c5.ask("/apis/metrics.k8s.io/v1beta1/nodes?labelSelector=" & encodeUrl("app=x"))
    check s5 == 400 and "nodes" in j5["message"].getStr
    var c6 = client("serverca.pem", "front-proxy-client")
    let (s6, j6) = c6.ask("/apis/metrics.k8s.io/v1beta1/pods?fieldSelector=" & encodeUrl("metadata.name=p1"))
    check s6 == 400 and "field selectors" in j6["message"].getStr
    var c4 = client("serverca.pem", "front-proxy-client")
    let (s4, j4) = c4.ask("/v1/series")
    check s4 == 404 and j4["kind"].getStr == "Status"

  test "label selectors choose the pods; a pod in no listing is left out when there is a selector":
    proc names(path: string): seq[string] =
      var c = client("serverca.pem", "front-proxy-client")
      let (s, j) = c.ask(path)
      doAssert s == 200, path
      for it in j["items"]: result.add it["metadata"]["name"].getStr
    const base = "/apis/metrics.k8s.io/v1beta1"
    check names(base & "/pods") == @["p1", "p2", "p3", "p4"]                    # no selector: all
    check names(base & "/pods?labelSelector=" & encodeUrl("app=web")) == @["p1", "p2"]
    check names(base & "/namespaces/b/pods?labelSelector=" & encodeUrl("app=web,tier=x")) == @["p2"]
    check names(base & "/pods?labelSelector=" & encodeUrl("app notin (web)")) == @["p3"]
    check names(base & "/pods?labelSelector=" & encodeUrl("tier")) == @["p2"]
    check names(base & "/pods?labelSelector=" & encodeUrl("!tier")) == @["p1", "p3"]
    check names(base & "/pods?labelSelector=" & encodeUrl("app in (web,db)")) == @["p1", "p2", "p3"]
    check names(base & "/namespaces/c/pods?labelSelector=" & encodeUrl("app!=x")) == newSeq[string]()
    check names(base & "/namespaces/c/pods") == @["p4"]
    check names(base & "/pods?labelSelector=") == @["p1", "p2", "p3", "p4"]

  test "a client from the right CA with a name that is not allowed gets 403":
    var c = client("serverca.pem", "someone-else")
    let (s, j) = c.ask("/apis/metrics.k8s.io/v1beta1/nodes")
    check s == 403 and j["reason"].getStr == "Forbidden"

  test "a client from another CA, or with no certificate, is refused":
    var c = client("serverca.pem", "stranger")
    expect HttpError:
      discard c.ask("/apis/metrics.k8s.io/v1beta1/nodes")
    var c2 = client("serverca.pem", "")
    expect HttpError:
      discard c2.ask("/apis/metrics.k8s.io/v1beta1/nodes")

junit.close()
removeDir(pki)
quit(if programResult == 0: 0 else: 1)
