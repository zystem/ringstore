## Writes DAYS days of synthetic data for the series of a mock cluster (6 nodes,
## PODS pods of one container) into a data directory, ending now, so that a
## replica started on it holds a full retention. The key names are the ones
## the scraper builds (kind, node, namespace, pod, container; field separator
## 0x1f). Used by the load check of docs/deploy.md.
##
##   nim c -d:release -o:build/genweek bench/genweek.nim
##   build/genweek DIR DAYS PODS

import std/[os, strutils, times]
import ringstore/store

proc main() =
  if paramCount() != 3: quit "usage: genweek DIR DAYS PODS"
  let dir = paramStr(1)
  let days = parseInt(paramStr(2))
  let pods = parseInt(paramStr(3))
  const step = 10
  createDir(dir)
  var st = newStore(dir, 6, defaultLevels(step))
  var keys: seq[string]
  for n in 0 ..< 6:
    keys.add "ncpu\x1fnode-" & $n & "\x1f\x1f\x1f"
    keys.add "nmem\x1fnode-" & $n & "\x1f\x1f\x1f"
  for i in 0 ..< pods:
    let tail = "\x1fnode-" & $(i mod 6) & "\x1fns-" & $(i mod 20) & "\x1fpod-" & align($i, 4, '0')
    keys.add "ccpu" & tail & "\x1fc"
    keys.add "cmem" & tail & "\x1fc"
    keys.add "pcpu" & tail & "\x1f"
    keys.add "pmem" & tail & "\x1f"
  let last = int64(epochTime()) div step - 12     # up to two minutes ago
  let first = last - int64(days) * 86400 div step
  stderr.writeLine "series=", keys.len, " slots=", last - first
  var slot = first
  while slot < last:
    st.advanceTo(slot)
    for i, k in keys:
      let v = float64(i mod 97) * float64(slot - first) * 0.01 + float64(i)
      st.add(k, slot, v)
    inc slot
    if (slot - first) mod 8640 == 0: stderr.writeLine "day ", (slot - first) div 8640
  st.flush()
  stderr.writeLine "added=", st.added, " late=", st.late, " dropped=", st.dropped,
    " bytes=", st.bytesWritten, " sealed_spans=", st.sealedSpans
  st.close()

main()
