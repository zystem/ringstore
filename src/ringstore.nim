## ringstore prototype: scrapes kubelet /metrics/resource of every node through
## the API server proxy, keeps the CPU and memory series in slot files.
##
##   ringstore run  --server=https://HOST:PORT --server-name=NAME --ca=FILE
##                  [--cert=FILE --key=FILE | --token-file=FILE] --data=DIR [--step=10]
##                  [--window-slots=6] [--raw-retention=SECONDS (14 days)]
##                  [--retention=SECONDS (30 days)] [--duration=SECONDS]
##                  [--listen=PORT [--bind=IPV4 (all)] [--workers=3] [--ready-port=PORT] --tls-ca=FILE --tls-cert=FILE --tls-key=FILE]
##                  [--stats-every=60] [--event-retention=SECONDS (365 days)]
##                  [--peers=HOST:PORT,... | --peer-dns=NAME:PORT] [--self-ip=IP]
##                  [--peer-server-name=ringstore] [--repair-every=60]
##                  [--ready-window=600] [--ready-grace=180] [--max-clock-skew=60]
##                  [--api-port=PORT --api-client-ca=FILE --api-cert=FILE --api-key=FILE
##                   [--api-allowed-names=front-proxy-client] [--api-max-age=180] [--api-read]]
##   ringstore dump --data=DIR
##   ringstore ready --port=PORT --tls-ca=FILE --tls-cert=FILE --tls-key=FILE
##                  [--host=127.0.0.1] [--server-name=ringstore]
##
## Stats lines go to stderr: one line of key=value every --stats-every seconds.
##
## A thread watches the pods and keeps the terminations of containers and the evictions of
## pods (podevents.nim, events.nim, docs/read-api.md): it needs the right to list and watch pods.
##
## Owners of pods (owners.nim) are listed (pods as PartialObjectMetadata, 10
## per page, the memory handed back to the system after) every 300 s, and at
## most every 30 s while a scrape shows a pod with no owner known; they are
## written with the windows and segments, and the read API stitches lanes
## with them (lanes.nim). Listing pods needs the right to list pods in every
## namespace.
##
## The metrics.k8s.io API (metricsapi.nim, docs/metrics-api.md) is served on
## --api-port, with an identity of its own: --api-client-ca is the CA of the
## aggregator's client certificate (requestheader-client-ca-file of the
## cluster), --api-cert and --api-key the server certificate the APIService
## trusts. Only clients whose certificate has one of --api-allowed-names as
## its common name are answered. The last two values of each series and the
## labels of the pods of the last listing (for ?labelSelector=) are kept in
## memory for it (snapshot.nim), and only when --api-port is given. With --api-read the same listener also
## serves the read API as the aggregated group ringstore.zystem.io (readapi.nim, docs/read-api.md): the API
## server authenticates and authorizes the reader.
##
## Our clock is checked against the cluster's, by the Date header of the API
## server's responses (clock.nim): when it differs by more than
## --max-clock-skew seconds (0 = no check) the round is scraped but nothing
## is stored, and the replica is not ready. See docs/clock.md.
##
## Readiness (ready.nim): GET /readyz of the read API answers 200 once the
## replica has caught up with its peers and scrapes, else 503 and why; the
## command `ringstore ready` asks it, for a probe. See docs/readiness.md.
##
## Replica repair (repair.nim) runs when --peers or --peer-dns is given. It
## needs --tls-ca, --tls-cert and --tls-key: the same mTLS identity serves our
## read API and calls the peers, whose certificates must carry the name
## --peer-server-name. --peer-dns is resolved before every pass (a headless
## Service names every replica); our own address (--self-ip, else the
## environment variable POD_IP) is left out. A pass asks every peer which
## units (sealed spans and windows) differ from ours: in the round after each
## window is flushed, and at least every --repair-every seconds. Queued units
## are repaired, the newest first, while more than 3 s are left in the step.

import std/[atomics, json, monotimes, nativesockets, net, os, sequtils, parseopt, posix, strutils, tables, times, uri]
import ringstore/[clock, events, http, owners, peak, podevents, prom, rate, ready, repair, server, snapshot, store, tls, codec]

var stopRequested {.global.} = false

proc onSignal(sig: cint) {.noconv.} = stopRequested = true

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

type FsAcc = object
  sum: float64          ## the rates of the devices of a container, added up
  bad: bool             ## a device with no rate yet: the sum would be too low, so it is not written

const PodPage = 10   ## pods per page: a page as a JsonNode is the peak

when defined(linux) and not defined(musl):
  proc mallocTrim(pad: csize_t): cint {.importc: "malloc_trim", header: "<malloc.h>".}
proc giveBack() =
  ## The pages are freed, but glibc keeps the memory; hand it back.
  when declared(mallocTrim): discard mallocTrim(0)

proc listPods(c: var HttpClient, withLabels: bool,
              each: proc (ns, pod: string, o: Owner, labels: string)) =
  ## Every pod's metadata, page by page, so a page is all that is in memory.
  var cont = ""
  while true:
    var body = ""
    let collect = proc (line: openArray[char]) =
      for ch in line: body.add ch
      body.add '\n'
    let status = c.get("/api/v1/pods?limit=" & $PodPage &
      (if cont.len > 0: "&continue=" & encodeUrl(cont) else: ""),
      "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1",
      collect, maxLine = 1 shl 20)
    if status != 200: raise newException(HttpError, "list pods: HTTP " & $status)
    let j = parseJson(body)
    for item in j{"items"}.getElems:
      let md = item{"metadata"}
      var labels = ""
      if withLabels and md{"labels"}.kind == JObject:
        for k, v in md["labels"].pairs: labels.add k & "=" & v.getStr & "\n"
      each(md{"namespace"}.getStr, md{"name"}.getStr, ownerOf(md), labels)
    cont = j{"metadata", "continue"}.getStr
    if cont.len == 0: break

proc splitHostPort(s: string): (string, int) =
  let i = s.rfind(':')
  if i <= 0: raise newException(ValueError, "HOST:PORT expected, got " & s)
  (s[0 ..< i], parseInt(s[i + 1 .. ^1]))

proc peerAddrs(opts: Table[string, string]): seq[(string, int)] =
  ## Peers from --peers and from the A records of --peer-dns, without us.
  let me = opts.getOrDefault("self-ip", getEnv("POD_IP"))
  for p in opts.getOrDefault("peers", "").split(','):
    if p.len > 0: result.add splitHostPort(p)
  if "peer-dns" in opts:
    let (name, port) = splitHostPort(opts["peer-dns"])
    let ai = getAddrInfo(name, Port(port), AF_INET, SOCK_STREAM, IPPROTO_TCP)
    var p = ai
    while p != nil:
      let a = getAddrString(p.ai_addr)
      if (a, port) notin result: result.add (a, port)
      p = p.ai_next
    freeAddrInfo(ai)
  result = result.filterIt(it[0] != me)

proc run(opts: Table[string, string]) =
  let server = parseUri(opts["server"])
  var c = HttpClient(host: server.hostname,
                     port: (if server.port.len > 0: parseInt(server.port) else: 443),
                     serverName: opts.getOrDefault("server-name", server.hostname))
  c.tokenFile = opts.getOrDefault("token-file", "")
  c.tls = newTlsClient(readFile(opts["ca"]),
                       (if "cert" in opts: readFile(opts["cert"]) else: ""),
                       (if "key" in opts: readFile(opts["key"]) else: ""))
  let step = parseInt(opts.getOrDefault("step", "10"))
  let statsEvery = parseInt(opts.getOrDefault("stats-every", "60"))
  let duration = parseInt(opts.getOrDefault("duration", "0"))
  var st = newStore(opts["data"], parseInt(opts.getOrDefault("window-slots", "6")),
                    defaultLevels(step,
                      parseInt(opts.getOrDefault("raw-retention", $(14 * 86400))),
                      parseInt(opts.getOrDefault("retention", $(30 * 86400)))))
  st.maintain(int64(epochTime()))   # seal what an earlier run left
  let repairing = "peers" in opts or "peer-dns" in opts
  let readyWindow = parseInt(opts.getOrDefault("ready-window", "600"))
  var rd = Readiness(startedAt: epochTime(), step: step, repairing: repairing,
                     grace: float(parseInt(opts.getOrDefault("ready-grace", "180"))))
  rd.update(epochTime(), 0)
  readyState.store(int(rd.state(epochTime())))
  if "listen" in opts:
    let bindTo = opts.getOrDefault("bind", "")
    if bindTo.len > 0:
      try:
        if parseIpAddress(bindTo).family != IPv4: raise newException(ValueError, "not IPv4")
      except ValueError:
        quit "--bind must be an IPv4 address, got: " & bindTo
    let workers = parseInt(opts.getOrDefault("workers", "3"))
    if workers < 1 or workers > 16: quit "--workers must be from 1 to 16, got: " & $workers
    var th {.global.}: Thread[ServerArgs]
    createThread(th, serve, ServerArgs(dir: opts["data"], port: parseInt(opts["listen"]), bindAddr: bindTo,
      workers: workers, probe: "ready-port" in opts,
      probePort: (if "ready-port" in opts: parseInt(opts["ready-port"]) else: 0),
      caPem: readFile(opts["tls-ca"]), certPem: readFile(opts["tls-cert"]),
      keyPem: readFile(opts["tls-key"])))
  let apiMaxAge = parseInt(opts.getOrDefault("api-max-age", "180"))
  let apiOn = "api-port" in opts
  if apiOn:
    for need in ["api-client-ca", "api-cert", "api-key"]:
      if need notin opts: quit "--api-port needs --" & need
    snapshot.init(shared)
    let bindTo = opts.getOrDefault("bind", "")
    var apiTh {.global.}: Thread[ApiArgs]
    createThread(apiTh, serveApi, ApiArgs(port: parseInt(opts["api-port"]), bindAddr: bindTo,
      caPem: readFile(opts["api-client-ca"]), certPem: readFile(opts["api-cert"]),
      keyPem: readFile(opts["api-key"]),
      allowedNames: opts.getOrDefault("api-allowed-names", "front-proxy-client").split(',').filterIt(it.len > 0),
      maxAge: apiMaxAge, dir: opts["data"], read: "api-read" in opts))
  var podsAt = 0.0
  var needPods = true
  var listed: seq[(string, string, Owner)]
  var podLabels: Table[string, string]   ## filled only when the metrics API is on
  let recordOwner = proc (ns, pod: string, o: Owner, labels: string) =
    listed.add (ns, pod, o)
    if apiOn: podLabels[podKey(ns, pod)] = labels
  var flushedSince = false           # a window was flushed: plan a pass
  let repairEvery = parseInt(opts.getOrDefault("repair-every", "60"))
  var rs: RepairState
  var lastPass = 0.0
  var pc = HttpClient(serverName: opts.getOrDefault("peer-server-name", "ringstore"))
  if repairing:
    pc.tls = newTlsClient(readFile(opts["tls-ca"]), readFile(opts["tls-cert"]),
                          readFile(opts["tls-key"]))
  var repairDeadline = 0.0         # a peer request ends before this time
  var repairTimeouts, repairReqMsMax = 0   # requests that ended at the deadline; the slowest request (since the last stats line)
  proc getter(host: string, port: int): Getter =
    result = proc (path: string, onLine: LineProc): int =
      pc.tls.close()               # the peer closes after each answer anyway
      pc.host = host
      pc.port = port
      # a peer that hangs must not cost us a scrape round
      let left = repairDeadline - epochTime()
      if left < 0.5: raise newException(StepOutOfTime, "no time left in this step")
      pc.timeoutMs = int(left * 1000)
      let t0 = getMonoTime()
      try:
        result = pc.get(path, "text/plain", onLine, maxLine = 256 * 1024)
      except CatchableError as e:
        # a request that ended at the deadline of the step ran out of time (the peer was busy): not a fault
        if epochTime() >= repairDeadline - 0.05:
          inc repairTimeouts
          raise newException(StepOutOfTime, "the request ended at the deadline of the step: " & e.msg)
        raise
      finally:
        repairReqMsMax = max(repairReqMsMax, int((getMonoTime() - t0).inMilliseconds))
  signal(SIGTERM, onSignal)
  signal(SIGINT, onSignal)
  let started = epochTime()
  var nodes: seq[string]
  var nodesAt = 0.0
  var rounds, errors, samples, roundMsMax: int
  var flushMsMax = 0
  var lastStats = started
  var cpuStart = cpuMs()
  # every signal and the events log are always on; the switches --signals and --events were removed
  for gone in ["signals", "events"]:
    if gone in opts:
      quit "--" & gone & " was removed: every signal and the events log are always on (drop the option)", 2
  let eventRetention = parseInt(opts.getOrDefault("event-retention", $(365 * 86400)))
  var evTh {.global.}: Thread[WatchArgs]
  createThread(evTh, watchPods, WatchArgs(host: server.hostname,
    port: (if server.port.len > 0: parseInt(server.port) else: 443),
    serverName: opts.getOrDefault("server-name", server.hostname),
    tokenFile: opts.getOrDefault("token-file", ""), caPem: readFile(opts["ca"]),
    certPem: (if "cert" in opts: readFile(opts["cert"]) else: ""),
    keyPem: (if "key" in opts: readFile(opts["key"]) else: ""), dir: opts["data"]))
  var rater = newRater(max(3 * step, 30))      # a rate over a longer gap would hide a burst
  var s: Sample
  var key = newStringOfCap(160)
  var rkey = newStringOfCap(160)
  var rates = 0
  var throttleRates = 0       # also the rates and values of memkinds, diskio and psi
  var starts = 0
  var cadvisorErrors = 0
  var fsAcc: Table[string, FsAcc]   # the disks of the node in hand: container series name -> sum of the device rates
  var perRate, thrRate: Table[uint64, float64]   # of the node in hand: the two counters come on lines far apart
  var node = ""
  var roundSlot = 0'i64
  let maxSkew = parseFloat(opts.getOrDefault("max-clock-skew", "60"))
  var storing = true
  var clockErr = 0.0
  var clockOffRounds = 0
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
      if storing and s.kind == kContainerMem:
        noteMem(s.namespace & "\x1f" & s.pod & "\x1f" & s.container,
                (if s.tsMs > 0: s.tsMs div 1000 else: roundSlot * step), int64(s.value))
      if storing and s.kind == kContainerStart:
        # the start time of the instance: the same for every replica, a new value is a restart
        rkey.setLen 0
        rkey.add "cstart"
        for i in 4 ..< key.len: rkey.add key[i]
        st.add(rkey, roundSlot, s.value)
        inc starts
      elif storing:
        st.add(key, roundSlot, s.value)
        if apiOn:
          shared.record(key, (if s.tsMs > 0: s.tsMs else: roundSlot * step * 1000), s.value)
        inc samples
        if s.kind == kContainerCpu:
          var cores: float64
          if rater.rate(keyHash(key), s.tsMs, s.value, roundSlot, cores):
            rkey.setLen 0
            rkey.add "crate"
            for i in 4 ..< key.len: rkey.add key[i]      # the key after the 4-letter kind
            st.add(rkey, roundSlot, cores)
            inc rates
      if s.kind == kPodCpu and not needPods and
          (not st.knowsOwner(s.namespace, s.pod) or (apiOn and not shared.knowsPod(s.namespace, s.pod))):
        needPods = true
  let onCadLine = proc (line: openArray[char]) =
    ## `/metrics/cadvisor`: only a real container (not the pod's cgroup, container="", and not the
    ## pause container, "POD"), and only the kinds of the signals that are on. `throttle`: `cthr`, the
    ## share of the periods that were throttled (0..1, no slot when the container had no period: idle, or
    ## no CPU limit), and `cthrs`, seconds throttled per second. `memkinds`: `crss`, `ccache` (bytes) and
    ## `cfail` (failcnt per second). `psi`: `cpsic`, `cpsim`, `cpsimf`, `cpsii` (seconds waiting or stalled
    ## per second). `diskio`: `crd`, `cwr` (bytes per second), summed over the devices at the end of the node.
    if not storing or not parseLine(line, s, cadvisor = true): return
    if s.container.len == 0 or s.container == "POD": return
    case s.kind
    of kCfsPeriods, kCfsThrottled, kCfsSeconds, kMemRss, kMemCache, kMemFail, kFsRead, kFsWrite,
       kPsiCpu, kPsiMemWait, kPsiMemStall, kPsiIo: discard
    else: return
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
    template store(name: string, v: float64) =
      rkey.setLen 0
      rkey.add name
      for i in 4 ..< key.len: rkey.add key[i]      # the key after the 4-letter kind
      st.add(rkey, roundSlot, v)
      inc throttleRates
    if s.kind in {kMemRss, kMemCache}:
      store((if s.kind == kMemRss: "crss" else: "ccache"), s.value)
      return
    if s.kind == kFsRead or s.kind == kFsWrite:
      # one counter per device: each has its own rate, and the container's rate is their sum, written
      # only when every device of the container gave a rate (a missing one would be a false dip)
      let name = (if s.kind == kFsRead: "crd" else: "cwr")
      var accKey = name
      for i in 4 ..< key.len: accKey.add key[i]
      key.add '\x1f'
      key.add s.device
      var perSec: float64
      let got = rater.rate(keyHash(key), s.tsMs, s.value, roundSlot, perSec)
      var acc = fsAcc.getOrDefault(accKey, FsAcc())
      if got: acc.sum += perSec else: acc.bad = true
      fsAcc[accKey] = acc
      return
    var perSec: float64
    if not rater.rate(keyHash(key), s.tsMs, s.value, roundSlot, perSec): return
    case s.kind
    of kCfsSeconds: store("cthrs", perSec)
    of kMemFail: store("cfail", perSec)
    of kPsiCpu: store("cpsic", perSec)
    of kPsiMemWait: store("cpsim", perSec)
    of kPsiMemStall: store("cpsimf", perSec)
    of kPsiIo: store("cpsii", perSec)
    else:
      # the two period counters meet under the container's own hash (the key without its kind)
      rkey.setLen 0
      for i in 4 ..< key.len: rkey.add key[i]
      let ck = keyHash(rkey)
      if s.kind == kCfsPeriods: perRate[ck] = perSec else: thrRate[ck] = perSec
      if ck in perRate and ck in thrRate and perRate[ck] > 0:
        store("cthr", min(1.0, thrRate[ck] / perRate[ck]))
  while not stopRequested:
    let now = epochTime()
    if duration > 0 and now - started >= float(duration): break
    try:
      if nodes.len == 0 or now - nodesAt > 300:
        nodes = listNodes(c)
        nodesAt = now
      if now - podsAt >= 300 or (needPods and now - podsAt >= 30):
        podsAt = now
        needPods = false
        listed.setLen 0
        try:
          listPods(c, apiOn, recordOwner)
          st.setOwners(listed)
          if apiOn: shared.setLabels(move podLabels)
        except CatchableError as e:
          inc errors
          stderr.writeLine "error: ", e.msg
        listed = @[]
        if apiOn: podLabels.clear()
        giveBack()
      let t0 = getMonoTime()
      # our clock against the cluster's; with a wrong one nothing is stored
      # (the round is still scraped, which keeps the cluster's time fresh)
      clockErr = c.clock.error(epochTime(), t0)
      let wrong = off(clockErr, maxSkew)
      if wrong != rd.clockOff:
        stderr.writeLine (if wrong: "clock: ours differs from the cluster's by " &
          formatFloat(clockErr, ffDecimal, 1) & " s: not storing"
          else: "clock: agrees with the cluster's again (" &
          formatFloat(clockErr, ffDecimal, 1) & " s): storing")
      rd.clockOff = wrong
      storing = not wrong
      if wrong: inc clockOffRounds
      roundSlot = int64(epochTime()) div step
      if storing:
        let t1 = getMonoTime()
        let before = st.flushes
        st.advanceTo(roundSlot)
        if st.flushes > before:
          flushedSince = true
          flushMsMax = max(flushMsMax, int((getMonoTime() - t1).inMilliseconds))
      var answered = 0
      st.meter.measure(phRound):
        for n in nodes:
          node = n
          let status = c.get("/api/v1/nodes/" & n & "/proxy/metrics/resource",
                             "text/plain", onLine)
          if status != 200: inc errors else: inc answered
          perRate.clear()
          fsAcc.clear()
          thrRate.clear()
          try:       # a node without cadvisor must not cost the round its resource series
            if c.get("/api/v1/nodes/" & n & "/proxy/metrics/cadvisor", "text/plain", onCadLine) != 200:
              inc cadvisorErrors
            elif storing:
              for name, acc in fsAcc:
                if not acc.bad:
                  st.add(name, roundSlot, acc.sum)
                  inc throttleRates
          except CatchableError as e:
            inc cadvisorErrors
            stderr.writeLine "cadvisor: ", n, ": ", e.msg
      if answered * 2 > nodes.len: rd.lastRoundOk = epochTime()   # a good round
      roundMsMax = max(roundMsMax, int((getMonoTime() - t0).inMilliseconds))
      inc rounds
      if rounds mod 360 == 0:
        pruneEvents(opts["data"], int64(epochTime()), eventRetention)
        sweepMem(int64(epochTime()), 3600)
      if rounds mod 60 == 0: rater.sweep(roundSlot, int64(600 div step + 1))
      if apiOn and rounds mod 30 == 0: shared.prune((roundSlot * step - 2 * apiMaxAge) * 1000)
    except CatchableError as e:
      inc errors
      stderr.writeLine "error: ", e.msg
    if epochTime() - lastStats >= float(statsEvery):
      let el = epochTime() - lastStats
      let cpu = cpuMs()
      stderr.writeLine "stats t=", int(epochTime() - started),
        " rss_kib=", statusKib("VmRSS"), " hwm_kib=", st.meter.hwm,
        " cpu_m=", formatFloat(float(cpu - cpuStart) / el, ffDecimal, 1),
        " series=", st.seriesCount, " samples=", samples, " added=", st.added,
        " late=", st.late, " rounds=", rounds, " errors=", errors,
        " round_ms_max=", roundMsMax, " flush_ms_max=", flushMsMax,
        " flushes=", st.flushes, " sealed_spans=", st.sealedSpans,
        " deleted_segments=", st.deletedSegments, " bytes_written=", st.bytesWritten,
        " write_errors=", st.writeErrors, " dropped=", st.dropped,
        " corrupt_files=", st.corruptFiles, " verified_files=", st.verifiedFiles,
        " bytes_verified=", st.bytesVerified,
        " repair_passes=", rs.passes, " repair_queue=", rs.queue.len,
        " repair_units_checked=", rs.unitsChecked, " repair_units_repaired=", rs.unitsRepaired,
        " repair_slots_filled=", rs.slotsFilled, " repair_filled_kinds=", filledKinds(rs), " rate_repeated=", rater.repeated, " repair_series_added=", rs.seriesAdded,
        " repair_owners_added=", rs.ownersAdded, " repair_errors=", rs.errors,
        " repair_deferred=", rs.deferred, " repair_timeouts=", repairTimeouts, " repair_req_ms_max=", repairReqMsMax,
        " peak_round_kib=", st.meter.rise(phRound), " peak_window_kib=", st.meter.rise(phWindow),
        " peak_seal_kib=", st.meter.rise(phSeal), " peak_scrub_kib=", st.meter.rise(phScrub),
        " peak_repair_plan_kib=", st.meter.rise(phRepairPlan), " peak_repair_work_kib=", st.meter.rise(phRepairWork),
        " clock_err_ms=", int(clockErr * 1000), " clock_off_rounds=", clockOffRounds,
        " ready=", int(rd.state(epochTime())) == 0,
        " tls=", c.tls.version, " connects=", c.connects, " requests=", c.requests,
        " tls_state_bytes=", fixedBytes(), " zstd_ctx_bytes=", zstdContextBytes(),
        " rates=", rates, " rater_series=", rater.len,
        " events=", evWritten.load, " event_seen=", evSeen.load, " event_relists=", evRelists.load,
        " event_errors=", evErrors.load, " event_corrupt_files=", evCorrupt.load, " event_repaired=", evMerged.load,
        " start_samples=", starts, " throttle_rates=", throttleRates, " cadvisor_errors=", cadvisorErrors
      lastStats = epochTime()
      cpuStart = cpu
      roundMsMax = 0
      flushMsMax = 0
      repairReqMsMax = 0
    # sleep to the next step boundary; repair first when there is time
    let next = (float(int64(epochTime()) div step + 1) * float(step))
    if repairing and next - epochTime() > 3.0 and not stopRequested:
      let now = epochTime()
      repairDeadline = next - 1.0
      if flushedSince or now - lastPass >= float(repairEvery):
        flushedSince = false
        lastPass = now
        inc rs.passes
        var everyoneAnswered = true
        try:
          st.meter.measure(phRepairPlan):
            for (h, p) in peerAddrs(opts):
              try:
                if rs.planOrDefer(st, h & ":" & $p, getter(h, p), int64(now)):
                  try:
                    discard repairEvents(opts["data"], getter(h, p), int64(epochTime()), eventRetention)
                  except StepOutOfTime:
                    inc rs.deferred       # the next pass goes on
                else:
                  everyoneAnswered = false    # the peer's units were not read: not caught up, but no fault
              except CatchableError as e:
                inc rs.errors
                everyoneAnswered = false
                stderr.writeLine "repair: ", h, ":", p, ": ", e.msg
        except CatchableError as e:
          inc rs.errors
          everyoneAnswered = false
          stderr.writeLine "repair: peers: ", e.msg
        rd.passDone = true
        rd.passOk = everyoneAnswered
      while rs.queue.len > 0 and next - epochTime() > 3.0 and not stopRequested:
        let u = rs.queue[0]
        rs.queue.delete(0)
        try:
          let (h, p) = splitHostPort(u.peer)
          st.meter.measure(phRepairWork):
            rs.work(st, u, getter(h, p), int64(epochTime()))
        except StepOutOfTime:
          rs.queue.insert(u, 0)      # goes on in the next step, its span stays unsealed
          inc rs.deferred
          break
        except CatchableError as e:
          inc rs.errors
          stderr.writeLine "repair: ", u.peer, " ", u.first, "+", u.slots, ": ", e.msg
    for p in st.quarantined:
      stderr.writeLine "corrupt file moved aside: ", p, ".bad"
    st.quarantined.setLen 0
    let wasCaughtUp = rd.caughtUp
    rd.update(epochTime(), rs.recentQueued(int64(epochTime()), readyWindow, step))
    if rd.caughtUp and not wasCaughtUp:
      stderr.writeLine "caught up with the peers after ", int(epochTime() - rd.startedAt), " s"
    readyState.store(int(rd.state(epochTime())))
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
  var line = "series=" & $seriesKeys(dir, 0).len & " disk_bytes=" & $disk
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

proc readyCheck(opts: Table[string, string]) =
  ## For a readiness probe: GET /readyz of a running replica over mTLS with
  ## the replica's own certificate; the answer is printed, and the exit
  ## status is 0 only when it is 200 (kubelet cannot present a client
  ## certificate itself, so the probe is an exec of this command).
  var c = HttpClient(host: opts.getOrDefault("host", "127.0.0.1"),
                     port: parseInt(opts["port"]),
                     serverName: opts.getOrDefault("server-name", "ringstore"),
                     timeoutMs: 5000)
  c.tls = newTlsClient(readFile(opts["tls-ca"]), readFile(opts["tls-cert"]),
                       readFile(opts["tls-key"]))
  var status = 0
  try:
    status = c.get("/readyz", "text/plain", proc (l: openArray[char]) =
      var s = newString(l.len)
      for i, ch in l: s[i] = ch
      echo s)
  except CatchableError as e:
    echo "not ready: ", e.msg
  c.tls.close()
  quit(if status == 200: 0 else: 1)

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
  of "ready": readyCheck(opts)
  else: quit "usage: ringstore run|dump|ready [options] (see the top of src/ringstore.nim)"

main()
