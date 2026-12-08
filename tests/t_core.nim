## Unit tests for the codec, the text parser and the slot store.
## Results: build/t_core.xml (JUnit) next to the console output.

import std/[math, os, random, sequtils, streams, tables, unittest]
import ringstore/[codec, prom, store]

let junit = newJUnitOutputFormatter(newFileStream("build/t_core.xml", fmWrite))
addOutputFormatter(junit)

proc roundTrip(present: seq[bool], vals: seq[float64]): bool =
  var p: seq[bool]
  var v: seq[float64]
  decodeBlock(zstdDecompress(zstdCompress(encodeBlock(present, vals)), maxInnerBytes()), p, v)
  if p != present or v.len != vals.len: return false
  for i in 0 ..< v.len:
    if cast[uint64](v[i]) != cast[uint64](vals[i]): return false
  true

suite "codec":
  test "counter with six decimals, all slots":
    var vals: seq[float64]
    var x = 1234.5
    for i in 0 ..< MaxSlots:
      x += 0.123456
      vals.add round(x * 1e6) / 1e6
    check roundTrip(newSeqWith(MaxSlots, true), vals)

  test "integers with gaps":
    var r = initRand(7)
    var present: seq[bool]
    var vals: seq[float64]
    for i in 0 ..< 700:
      let p = r.rand(9) > 1
      present.add p
      if p: vals.add float64(100_000_000 + r.rand(5_000_000))
    check roundTrip(present, vals)

  test "values without a decimal scale fall back and stay exact":
    var r = initRand(11)
    var vals: seq[float64]
    for i in 0 ..< 300: vals.add r.rand(1.0)
    vals.add NaN
    vals.add -0.0
    vals.add 1e300
    check roundTrip(newSeqWith(vals.len, true), vals)

  test "empty and single-value blocks":
    check roundTrip(@[false, false, false], @[])
    check roundTrip(@[true], @[42.0])

  test "corrupt input raises ValueError":
    let good = encodeBlock(newSeqWith(10, true), @[1.0, 2, 3, 4, 5, 6, 7, 8, 9, 10])
    var p: seq[bool]
    var v: seq[float64]
    expect ValueError:
      decodeBlock(good[0 ..< good.len - 3], p, v)
    expect ValueError:
      decodeBlock(@[0xff'u8, 0xff, 0], p, v)

suite "prom":
  test "container line with timestamp":
    var s: Sample
    check parseLine("container_cpu_usage_seconds_total{container=\"a\",namespace=\"ns\",pod=\"p-1\"} 520.815425 1796749272212", s)
    check s.kind == kContainerCpu
    check s.container == "a" and s.namespace == "ns" and s.pod == "p-1"
    check s.value == 520.815425
    check s.tsMs == 1796749272212

  test "node line without labels or timestamp":
    var s: Sample
    check parseLine("node_memory_working_set_bytes 1.2345e+09", s)
    check s.kind == kNodeMem and s.value == 1.2345e9 and s.tsMs == 0

  test "escapes in label values":
    var s: Sample
    check parseLine("pod_memory_working_set_bytes{namespace=\"a\\\"b\",pod=\"x\\\\y\"} 7", s)
    check s.namespace == "a\"b" and s.pod == "x\\y"

  test "comments and other series are skipped":
    var s: Sample
    check not parseLine("# HELP container_cpu_usage_seconds_total x", s)
    check not parseLine("scrape_error 0", s)
    check not parseLine("container_start_time_seconds{pod=\"p\"} 1", s)
    check not parseLine("", s)

suite "store":
  let dir = getTempDir() / "ringstore-t-core"
  # level 0: 10 s, span 720 slots; level 1: 30 s, span 960 slots (8 h)
  let levels = defaultLevels(10, 0, 0)
  const base = 1_000_000'i64 * 2880      # level-0 slot at the start of a level-1 span

  setup:
    removeDir(dir)

  proc fill(st: var Store, key: string, fromSlot, toSlot: int64,
            expected: var seq[(int64, float64)], skip = 7) =
    ## One sample per slot (except every `skip`-th), flushing at window ends.
    for slot in fromSlot ..< toSlot:
      if slot mod skip != 3:
        let v = float64(slot - base) * 0.25
        st.add(key, slot, v)
        expected.add (slot * 10, v)
      if (slot + 1) mod st.windowSlots == 0: st.flush()

  proc counts(level: int): (int, int) =
    for (k, first, path) in tableFiles(levelDir(dir, level)):
      if k == 's': inc result[0] else: inc result[1]

  test "windows are written and read back":
    var st = newStore(dir, 30, levels)
    var expected: seq[(int64, float64)]
    st.fill("k1", base, base + 5 * 30, expected)
    st.close()
    check history(dir, "k1") == expected
    check st.writeErrors == 0 and st.late == 0

  test "a finished span is sealed and its aggregates go one level up":
    var st = newStore(dir, 30, levels)
    var expected: seq[(int64, float64)]
    st.fill("a", base, base + 720 + 60, expected, skip = 1000)
    st.close()
    check counts(0) == (1, 2)             # one segment, two windows of the new span
    check counts(1) == (0, 1)             # one level-1 window: the sealed span
    check st.sealedSpans == 1
    check history(dir, "a") == expected
    # level 1, slot 0 covers level-0 slots 0, 1, 2 (values 0, 0.25, 0.5)
    let t0 = base * 10
    check history(dir, "a", 1, 0)[0] == (t0, 0.5)     # last
    check history(dir, "a", 1, 1)[0] == (t0, 0.0)     # min
    check history(dir, "a", 1, 2)[0] == (t0, 0.5)     # max
    check history(dir, "a", 1, 3)[0] == (t0, 0.25)    # avg
    check history(dir, "a", 1, 0).len == 240

  test "a level-1 span is sealed after four level-0 spans":
    var st = newStore(dir, 30, levels)
    var expected: seq[(int64, float64)]
    st.fill("b", base, base + 2880 + 30, expected, skip = 1000)
    st.close()
    check counts(0) == (4, 1)
    check counts(1) == (1, 0)
    let h = history(dir, "b", 1, 2)       # max of each 30 s
    check h.len == 960
    check h[^1] == ((base + 2879) div 3 * 30, float64(2879) * 0.25)
    check st.writeErrors == 0

  test "retention deletes whole old segments":
    let lv = @[LevelSpec(step: 10, spanSlots: 720, retentionSpans: 1)]
    var st = newStore(dir, 30, lv)
    var expected: seq[(int64, float64)]
    st.fill("r", base, base + 3 * 720 + 60, expected, skip = 1000)
    st.close()
    var segs: seq[int64]
    for (k, first, path) in tableFiles(levelDir(dir, 0)):
      if k == 's': segs.add first
    check st.deletedSegments >= 1
    check segs == @[base + 2 * 720]       # only the span before the current one
    let h = history(dir, "r")
    check h.len > 0 and h[0][0] >= (base + 2 * 720) * 10

  test "late samples are counted, not stored":
    var st = newStore(dir, 30, levels)
    st.add("k3", base, 1.0)
    st.flush()
    st.add("k3", base + 1, 2.0)           # before the new window
    check st.late == 1
    st.close()

  test "a restart keeps ids and the later copy of a window wins":
    var st = newStore(dir, 30, levels)
    st.add("x", base, 1.0)
    st.add("y", base, 5.0)
    st.flush()
    st.close()
    var st2 = newStore(dir, 30, levels)
    check st2.seriesCount == 2
    st2.add("y", base + 1, 6.0)           # same window as before the restart
    st2.add("y", base, 7.0)
    st2.flush()
    st2.close()
    check history(dir, "x") == @[(base * 10, 1.0)]
    check history(dir, "y") == @[(base * 10, 7.0), ((base + 1) * 10, 6.0)]
    check keyNames(dir).len == 2

  test "a torn tail of keys.log is ignored":
    var st = newStore(dir, 30, levels)
    st.add("ok", base, 1.0)
    st.flush()
    st.close()
    let f = open(dir / "keys.log", fmAppend)
    f.write "\x05\x00\x00\x00\x09\x00ab"       # says 9 bytes, has 2
    f.close()
    var st2 = newStore(dir, 30, levels)
    check st2.seriesCount == 1
    st2.close()

junit.close()
