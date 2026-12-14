## Memory peak of writing a window and of sealing a span (docs/measurements/2026-12-14-seal-memory.md).
##
##   nim c -r -d:release --mm:orc -d:useMalloc -p:src tools/seal_mem.nim 7200 6
##
## Arguments: the number of series and the slots of a window. It fills one span
## (720 slots) of that many series, a flush at each window end, and prints for each
## of the first two flushes and for the one that seals the span how far the peak
## of the process rose above its size just before the flush (VmHWM is reset with
## /proc/self/clear_refs before each flush). The data is in a temporary directory.
import std/[os, strutils]
import ringstore/store

proc kb(field: string): int =
  for l in lines("/proc/self/status"):
    if l.startsWith(field & ":"):
      return parseInt(l.splitWhitespace()[1])

proc hwmReset() =
  writeFile("/proc/self/clear_refs", "5")   # reset VmHWM

type IoCount = tuple[syscw, wchar, writeBytes: int]

proc ioNow(): IoCount =
  ## /proc/self/io: write calls, bytes given to write(2), bytes sent to storage.
  for l in lines("/proc/self/io"):
    let p = l.splitWhitespace()
    if p.len == 2:
      case p[0]
      of "syscw:": result.syscw = parseInt(p[1])
      of "wchar:": result.wchar = parseInt(p[1])
      of "write_bytes:": result.writeBytes = parseInt(p[1])
      else: discard

proc `-`(a, b: IoCount): IoCount =
  (a.syscw - b.syscw, a.wchar - b.wchar, a.writeBytes - b.writeBytes)

proc show(c: IoCount): string =
  " write_calls=" & $c.syscw & " write_kib=" & $(c.wchar div 1024) &
    " to_storage_kib=" & $(c.writeBytes div 1024)

let dir = getTempDir() / "ringstore-seal-mem"
removeDir(dir)
let levels = defaultLevels(10, 7 * 86400, 30 * 86400)
let base = 1_000_000'i64 * 2880
let nseries = parseInt(paramStr(1))
let ws = parseInt(paramStr(2))
var st = newStore(dir, ws, levels)
var keys: seq[string]
for i in 0 ..< nseries:
  keys.add "cpu_cores/namespace-" & $(i mod 40) & "/some-deployment-name-" & $(i div 3) & "-5f6d7b8c9d-abcde/container-" & $(i mod 3)
for slot in base ..< base + 720:
  for k in keys: st.add(k, slot, float64(slot) * 0.5 + float64(k.len))
  if (slot + 1) mod st.windowSlots == 0:
    hwmReset()
    let r0 = kb("VmRSS")
    let sp = st.sealedSpans
    let io0 = ioNow()
    st.flush()
    let io = ioNow() - io0
    if st.sealedSpans != sp or slot < base + 12:
      echo "flush at slot+", slot - base, " sealed=", st.sealedSpans, " rss_before=", r0, " rss_after=", kb("VmRSS"), " hwm=", kb("VmHWM"), " peak_over_before=", kb("VmHWM") - r0, show(io)
echo "before seal: rss=", kb("VmRSS"), " hwm=", kb("VmHWM"), " files=", st.sealedSpans
hwmReset()
echo "after reset: hwm=", kb("VmHWM"), " rss=", kb("VmRSS")
let ioSeal0 = ioNow()
st.maintain((base + 720) * 10 + 5)
echo "seal: sealed=", st.sealedSpans, " rss=", kb("VmRSS"), " hwm=", kb("VmHWM"), show(ioNow() - ioSeal0)
