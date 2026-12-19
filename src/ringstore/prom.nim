## Parser for the lines of kubelet `/metrics/resource` and, with `cadvisor`,
## of `/metrics/cadvisor` (Prometheus text format). Only the series ringstore
## keeps are returned; the rest is skipped without allocating. The two
## endpoints are never mixed: cadvisor also has a `container_cpu_usage_seconds_total`,
## with other labels, that must not be taken for the one of `/metrics/resource`.

import std/parseutils

type
  Kind* = enum
    kNone, kContainerCpu, kContainerMem, kPodCpu, kPodMem, kNodeCpu, kNodeMem,
    kContainerStart,                         ## `/metrics/resource`, kept only with the signal `start`
    kCfsPeriods, kCfsThrottled, kCfsSeconds,  ## cadvisor only
    kMemRss, kMemCache, kMemFail,             ## cadvisor only: signal `memkinds`
    kFsRead, kFsWrite,                        ## cadvisor only: signal `diskio`, one line per device
    kPsiCpu, kPsiMemWait, kPsiMemStall, kPsiIo  ## cadvisor only: signal `psi`
  Sample* = object
    kind*: Kind
    namespace*, pod*, container*, device*: string
    value*: float64
    tsMs*: int64     ## 0 when the line has no timestamp

const kindNames: array[Kind, string] = ["", "container_cpu_usage_seconds_total",
  "container_memory_working_set_bytes", "pod_cpu_usage_seconds_total",
  "pod_memory_working_set_bytes", "node_cpu_usage_seconds_total",
  "node_memory_working_set_bytes", "container_start_time_seconds",
  "container_cpu_cfs_periods_total",
  "container_cpu_cfs_throttled_periods_total", "container_cpu_cfs_throttled_seconds_total",
  "container_memory_rss", "container_memory_cache", "container_memory_failcnt",
  "container_fs_reads_bytes_total", "container_fs_writes_bytes_total",
  "container_pressure_cpu_waiting_seconds_total", "container_pressure_memory_waiting_seconds_total",
  "container_pressure_memory_stalled_seconds_total", "container_pressure_io_waiting_seconds_total"]

const kindCodes*: array[Kind, string] = ["", "ccpu", "cmem", "pcpu", "pmem", "ncpu", "nmem", "cstt",
  "cfsp", "cfst", "cfss", "mrss", "mcac", "mfal", "fsrd", "fswr", "pscw", "psmw", "psms", "psiw"]
  ## "cstt" and all the codes after it are never stored as they are

proc eq(line: openArray[char], a, b: int, s: string): bool {.inline.} =
  if b - a != s.len: return false
  for i in 0 ..< s.len:
    if line[a + i] != s[i]: return false
  true

proc parseLine*(line: openArray[char], s: var Sample, cadvisor = false): bool =
  ## true when `s` was filled with a kept series.
  if line.len == 0 or line[0] == '#': return false
  var i = 0
  while i < line.len and line[i] notin {'{', ' '}: inc i
  s.kind = kNone
  for k in (if cadvisor: kCfsPeriods else: kContainerCpu) .. (if cadvisor: kPsiIo else: kContainerStart):
    if eq(line, 0, i, kindNames[k]):
      s.kind = k
      break
  if s.kind == kNone: return false
  s.namespace.setLen 0
  s.pod.setLen 0
  s.container.setLen 0
  s.device.setLen 0
  if i < line.len and line[i] == '{':
    inc i
    while i < line.len and line[i] != '}':
      let ks = i
      while i < line.len and line[i] != '=': inc i
      let ke = i
      i += 2                        # ="
      var target: ptr string = nil
      if eq(line, ks, ke, "namespace"): target = s.namespace.addr
      elif eq(line, ks, ke, "pod"): target = s.pod.addr
      elif eq(line, ks, ke, "container"): target = s.container.addr
      elif eq(line, ks, ke, "device"): target = s.device.addr
      while i < line.len and line[i] != '"':
        var c = line[i]
        if c == '\\' and i + 1 < line.len:
          inc i
          c = (if line[i] == 'n': '\n' else: line[i])
        if target != nil: target[].add c
        inc i
      inc i                         # closing quote
      if i < line.len and line[i] == ',': inc i
    inc i                           # }
  while i < line.len and line[i] == ' ': inc i
  if i >= line.len: return false    # a line cut inside its labels, or with no value
  # Nim's float parser adds the digits up in an integer, so more than 19 digits of the number or more than a few of
  # its exponent overflow it. A kubelet writes at most 17 significant digits and an exponent of 3 digits (above 999
  # the value is zero or infinite): a line with more is not trusted.
  var digits = 0
  var expDigits = 0
  var inExp = false
  var j = i
  while j < line.len and line[j] != ' ':
    if line[j] in {'0' .. '9'}:
      if inExp: inc expDigits
      else: inc digits
    elif line[j] in {'e', 'E'}: inExp = true
    inc j
  if digits > 19 or expDigits > 5: return false
  let used = parseFloat(line.toOpenArray(i, line.len - 1), s.value)
  if used == 0: return false
  i += used
  while i < line.len and line[i] == ' ': inc i
  s.tsMs = 0
  if i < line.len:
    var ts: BiggestInt
    try:
      if parseBiggestInt(line.toOpenArray(i, line.len - 1), ts) > 0: s.tsMs = ts
    except ValueError:
      return false                  # a timestamp that does not fit: the line is not trusted
  true
