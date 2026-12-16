## Memory of the replica port with 1 and with 3 workers, and with the probe listener
## (docs/measurements/2026-12-16-port-threads.md).
##
##   nim c -r -d:release --mm:orc -d:useMalloc --threads:on -p:src tools/port_mem.nim WORKERS PROBE(0|1) CLIENTS
##
## The parent makes a test PKI and a data directory (3 000 series, 3 windows) and starts itself as the
## server: a separate process, so that the clients' memory is not in the numbers. Then CLIENTS threads read
## /v1/series and /v1/range 200 times each. The numbers are VmRSS and VmHWM of the server process, read from
## /proc/PID/status: after the start, and after the load.
import std/[os, osproc, streams, strutils, atomics]
import ringstore/[http, server, store, tls]
import ../tests/testpki

proc kb(pid: int, field: string): int =
  for l in lines("/proc/" & $pid & "/status"):
    if l.startsWith(field & ":"): return parseInt(l.splitWhitespace()[1])

let work = getTempDir() / "ringstore-port-mem"

proc runServer() =
  let workers = parseInt(paramStr(2))
  let probe = paramStr(3) == "1"
  let pem = proc (n: string): string = readFile(work / "pki" / n)
  var th: Thread[ServerArgs]
  createThread(th, serve, ServerArgs(dir: work / "data", caPem: pem("ca.pem"), certPem: pem("node.pem"),
                                     keyPem: pem("node.key"), port: 0, workers: workers, probe: probe))
  while boundPort.load == 0: sleep(10)
  echo boundPort.load
  stdout.flushFile
  while true: sleep(1000)

proc prepare() =
  removeDir(work)
  createDir(work / "pki")
  makeCa(work / "pki", "ca")
  makeCert(work / "pki", "ca", "node", "ringstore-test")
  const base = 1_000_000'i64 * 2880
  var st = newStore(work / "data", 6, defaultLevels(10, 7 * 86400, 30 * 86400))
  for slot in base ..< base + 18:
    for i in 0 ..< 3000:
      st.add("cpu_cores/namespace-" & $(i mod 40) & "/some-deployment-" & $(i div 3) & "-5f6d7b8c9d-abcde/c-" & $(i mod 3),
             slot, float64(slot) * 0.5 + float64(i))
    if (slot + 1) mod 6 == 0: st.flush()
  st.close()

var gPort: int
var gErrors: Atomic[int]

proc load(rounds: int) {.thread.} =
  {.cast(gcsafe).}:
    var c = HttpClient(host: "127.0.0.1", port: gPort, serverName: "ringstore-test")
    c.tls = newTlsClient(readFile(work / "pki" / "ca.pem"), readFile(work / "pki" / "node.pem"),
                         readFile(work / "pki" / "node.key"))
    for i in 0 ..< rounds:
      try:
        discard c.get("/v1/series", "text/plain", proc (l: openArray[char]) = discard)
      except CatchableError:
        gErrors.atomicInc

if paramCount() >= 1 and paramStr(1) == "server":
  runServer()
else:
  let workers = paramStr(1)
  let probe = paramStr(2)
  let clients = parseInt(paramStr(3))
  prepare()
  let p = startProcess(getAppFilename(), args = ["server", workers, probe], options = {poStdErrToStdOut})
  gPort = parseInt(p.outputStream.readLine().strip())
  let pid = p.processID
  sleep(500)
  echo "workers=", workers, " probe=", probe, " clients=", clients
  echo "after start: rss_kib=", kb(pid, "VmRSS"), " hwm_kib=", kb(pid, "VmHWM"), " threads=", kb(pid, "Threads")
  var ths = newSeq[Thread[int]](clients)
  for i in 0 ..< clients: createThread(ths[i], load, 200)
  joinThreads(ths)
  echo "after load : rss_kib=", kb(pid, "VmRSS"), " hwm_kib=", kb(pid, "VmHWM"), " threads=", kb(pid, "Threads"), " client_errors=", gErrors.load
  p.terminate()
  discard p.waitForExit()
  p.close()
