## ringstore prototype: scrapes kubelet /metrics/resource of every node through
## the API server proxy, keeps the CPU and memory series in slot files.
##
##   ringstore run  --server=https://HOST:PORT --server-name=NAME --ca=FILE
##                  [--cert=FILE --key=FILE] --data=DIR [--step=10]
##                  [--window-slots=30] [--raw-retention=SECONDS (7 days)]
##                  [--retention=SECONDS (30 days)] [--duration=SECONDS]
##                  [--listen=PORT --tls-ca=FILE --tls-cert=FILE --tls-key=FILE]
##                  [--stats-every=60]
##   ringstore dump --data=DIR
##
## Stats lines go to stderr: one line of key=value every --stats-every seconds.

import std/[json, monotimes, os, parseopt, posix, strutils, tables, times, uri]
import ringstore/[http, prom, server, store, tls, codec]

var stopRequested {.global.} = false

proc onSignal(sig: cint) {.noconv.} = stopRequested = true

proc statusValue(field: string): int =
  ## kB value of a field in /proc/self/status (VmRSS, VmHWM, ...).
  for line in lines("/proc/self/status"):
    if line.startsWith(field & ":"):
      return parseInt(line.split(':')[1].strip.split(' ')[0])

proc cpuMs(): int64 =
  var ru: Rusage
  discard getrusage(RUSAGE_SELF, ru.addr)
  (int64(ru.ru_utime.tv_sec) + int64(ru.ru_stime.tv_sec)) * 1000 +
    (int64(ru.ru_utime.tv_usec) + int64(ru.ru_stime.tv_usec)) div 1000

proc listNodes(c: var HttpClient): seq[string] =
  var body = ""
  let collect = proc (line: openArray[char]) =
    for ch in line: body.add ch
    body.add '\n'
  let status = c.get("/api/v1/nodes",
    "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1",
    collect, maxLine = 1 shl 20)
  if status != 200: raise newException(HttpError, "list nodes: HTTP " & $status)
  for item in parseJson(body)["items"]:
    result.add item["metadata"]["name"].getStr

proc run(opts: Table[string, string]) =
  let server = parseUri(opts["server"])
  var c = HttpClient(host: server.hostname,
                     port: (if server.port.len > 0: parseInt(server.port) else: 443),
                     serverName: opts.getOrDefault("server-name", server.hostname))
  c.tls = newTlsClient(readFile(opts["ca"]),
                       (if "cert" in opts: readFile(opts["cert"]) else: ""),
                       (if "key" in opts: readFile(opts["key"]) else: ""))
  let step = parseInt(opts.getOrDefault("step", "10"))
  let statsEvery = parseInt(opts.getOrDefault("stats-every", "60"))
  let duration = parseInt(opts.getOrDefault("duration", "0"))
  var st = newStore(opts["data"], parseInt(opts.getOrDefault("window-slots", "30")),
                    defaultLevels(step,
                      parseInt(opts.getOrDefault("raw-retention", $(7 * 86400))),
                      parseInt(opts.getOrDefault("retention", $(30 * 86400)))))
  st.maintain(int64(epochTime()))   # seal what an earlier run left
  if "listen" in opts:
    var th {.global.}: Thread[ServerArgs]
    createThread(th, serve, ServerArgs(dir: opts["data"], port: parseInt(opts["listen"]),
      caPem: readFile(opts["tls-ca"]), certPem: readFile(opts["tls-cert"]),
      keyPem: readFile(opts["tls-key"])))
  signal(SIGTERM, onSignal)
  signal(SIGINT, onSignal)
  let started = epochTime()
  var nodes: seq[string]
  var nodesAt = 0.0
  var rounds, errors, samples, roundMsMax: int
  var flushMsMax = 0
  var lastStats = started
  var cpuStart = cpuMs()
  var s: Sample
  var key = newStringOfCap(160)
  var node = ""
  var roundSlot = 0'i64
  let onLine = proc (line: openArray[char]) =
    if parseLine(line, s):
      key.setLen 0
      key.add kindCodes[s.kind]
      key.add '\x1f'
      key.add node
      key.add '\x1f'
      key.add s.namespace
      key.add '\x1f'
      key.add s.pod
      key.add '\x1f'
      key.add s.container
      # the slot of the scrape round, not the kubelet timestamp: cgroup stats
      # can be older than one step, and a slot holds the latest value known
      st.add(key, roundSlot, s.value)
      inc samples
  while not stopRequested:
    let now = epochTime()
    if duration > 0 and now - started >= float(duration): break
    try:
      if nodes.len == 0 or now - nodesAt > 300:
        nodes = listNodes(c)
        nodesAt = now
      let t0 = getMonoTime()
      roundSlot = int64(epochTime()) div step
      while st.window > 0 and roundSlot >= st.window + st.windowSlots:
        let t1 = getMonoTime()
        st.flush()
        flushMsMax = max(flushMsMax, int((getMonoTime() - t1).inMilliseconds))
      for n in nodes:
        node = n
        let status = c.get("/api/v1/nodes/" & n & "/proxy/metrics/resource",
                           "text/plain", onLine)
        if status != 200: inc errors
      roundMsMax = max(roundMsMax, int((getMonoTime() - t0).inMilliseconds))
      inc rounds
    except CatchableError as e:
      inc errors
      stderr.writeLine "error: ", e.msg
    if epochTime() - lastStats >= float(statsEvery):
      let el = epochTime() - lastStats
      let cpu = cpuMs()
      stderr.writeLine "stats t=", int(epochTime() - started),
        " rss_kib=", statusValue("VmRSS"), " hwm_kib=", statusValue("VmHWM"),
        " cpu_m=", formatFloat(float(cpu - cpuStart) / el, ffDecimal, 1),
        " series=", st.seriesCount, " samples=", samples, " added=", st.added,
        " late=", st.late, " rounds=", rounds, " errors=", errors,
        " round_ms_max=", roundMsMax, " flush_ms_max=", flushMsMax,
        " flushes=", st.flushes, " sealed_spans=", st.sealedSpans,
        " deleted_segments=", st.deletedSegments, " bytes_written=", st.bytesWritten,
        " write_errors=", st.writeErrors,
        " tls=", c.tls.version, " connects=", c.connects, " requests=", c.requests,
        " tls_state_bytes=", fixedBytes(), " zstd_ctx_bytes=", zstdContextBytes()
      lastStats = epochTime()
      cpuStart = cpu
      roundMsMax = 0
      flushMsMax = 0
    # sleep to the next step boundary
    let next = (float(int64(epochTime()) div step + 1) * float(step))
    var left = next - epochTime()
    while left > 0 and not stopRequested:
      sleep(int(min(left, 0.5) * 1000))
      left = next - epochTime()
  st.flush()
  st.close()
  c.tls.close()
  stderr.writeLine "stopped: series=", st.seriesCount, " added=", st.added,
                   " late=", st.late, " write_errors=", st.writeErrors

proc dump(opts: Table[string, string]) =
  let dir = opts["data"]
  var disk: int64
  for path in walkDirRec(dir):
    var sb: Stat
    if stat(path.cstring, sb) == 0: disk += int64(sb.st_blocks) * 512
  var payload: seq[byte]
  var blocks: Blocks
  var line = "series=" & $keyNames(dir).len & " disk_bytes=" & $disk
  var rawPoints = 0
  for level in 0 .. 9:
    if not dirExists(levelDir(dir, level)): break
    var windows, segments, entries, points: int
    for (kind, first, path) in tableFiles(levelDir(dir, level)):
      if kind == 'w': inc windows else: inc segments
      var t = openTable(path)
      for e in t.entries:
        t.readEntry(e, payload)
        decodeEntry(t, payload, blocks)
        inc entries
        points += blocks[0].vals.len
      t.close()
    if level == 0: rawPoints = points
    line.add " l" & $level & ":segments=" & $segments & ",windows=" & $windows &
             ",entries=" & $entries & ",points=" & $points
  line.add " disk_bytes_per_raw_point=" & formatFloat(float(disk) / max(rawPoints, 1).float, ffDecimal, 2)
  echo line
  if "key" in opts:
    let level = parseInt(opts.getOrDefault("level", "0"))
    let agg = find(AggNames, opts.getOrDefault("agg", "last"))
    for (sec, val) in history(dir, opts["key"], level, agg): echo sec, " ", val

proc main() =
  var cmd = ""
  var opts = initTable[string, string]()
  for kind, k, v in getopt():
    case kind
    of cmdArgument: cmd = k
    of cmdLongOption, cmdShortOption: opts[k] = v
    of cmdEnd: discard
  case cmd
  of "run": run(opts)
  of "dump": dump(opts)
  else: quit "usage: ringstore run|dump [options] (see the top of src/ringstore.nim)"

main()
