## Unit tests for the codec, the text parser and the slot store.
## Results: build/t_core.xml (JUnit) next to the console output.

import std/[math, os, random, sequtils, streams, strutils, tables, unittest]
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

  test "a line cut inside its labels or before its value is not a sample (found by t_fuzz)":
    var s: Sample
    check not parseLine("container_cpu_usage_seconds_total{container=\"c\",namespace=\"n", s)
    check not parseLine("container_cpu_usage_seconds_total{container=", s)
    check not parseLine("container_cpu_usage_seconds_total{", s)
    check not parseLine("container_cpu_usage_seconds_total{container=\"c\"}", s)
    check not parseLine("node_cpu_usage_seconds_total", s)
    check not parseLine("node_cpu_usage_seconds_total ", s)
    check not parseLine("node_cpu_usage_seconds_total 1 99999999999999999999999", s)

  test "comments and other series are skipped":
    var s: Sample
    check not parseLine("# HELP container_cpu_usage_seconds_total x", s)
    check not parseLine("scrape_error 0", s)
    check not parseLine("machine_cpu_cores 4", s)
    check not parseLine("", s)

  test "the start time of a container is a kept line in resource mode and not in cadvisor mode":
    var s: Sample
    let line = "container_start_time_seconds{container=\"c\",namespace=\"ns\",pod=\"p\"} 1.796749e+09 1796749272212"
    check parseLine(line, s)
    check s.kind == kContainerStart and s.container == "c" and s.value == 1.796749e+09
    check not parseLine(line, s, cadvisor = true)

  test "cadvisor mode keeps only the three CFS counters, and resource mode does not see them":
    var s: Sample
    let lab = "{container=\"c\",namespace=\"ns\",pod=\"p\"} 7 1796749272212"
    check parseLine("container_cpu_cfs_periods_total" & lab, s, cadvisor = true)
    check s.kind == kCfsPeriods and s.container == "c" and s.value == 7.0 and s.tsMs == 1796749272212
    check parseLine("container_cpu_cfs_throttled_periods_total" & lab, s, cadvisor = true)
    check s.kind == kCfsThrottled
    check parseLine("container_cpu_cfs_throttled_seconds_total" & lab, s, cadvisor = true)
    check s.kind == kCfsSeconds
    # the cadvisor's own usage counter (other labels) is not the resource one
    check not parseLine("container_cpu_usage_seconds_total{container=\"c\",cpu=\"total\"} 1 5", s, cadvisor = true)
    check not parseLine("container_cpu_cfs_periods_total" & lab, s)
    check not parseLine("container_cpu_cfs_throttled_periods_totalx" & lab, s, cadvisor = true)

  test "cadvisor mode keeps the memory kinds, the disk counters with their device, and the pressure counters":
    var s: Sample
    let lab = "{container=\"c\",namespace=\"ns\",pod=\"p\"} 7 1796749272212"
    let dlab = "{container=\"c\",device=\"/dev/sda\",namespace=\"ns\",pod=\"p\"} 7 1796749272212"
    for (name, kind) in [("container_memory_rss", kMemRss), ("container_memory_cache", kMemCache),
                         ("container_memory_failcnt", kMemFail),
                         ("container_pressure_cpu_waiting_seconds_total", kPsiCpu),
                         ("container_pressure_memory_waiting_seconds_total", kPsiMemWait),
                         ("container_pressure_memory_stalled_seconds_total", kPsiMemStall),
                         ("container_pressure_io_waiting_seconds_total", kPsiIo)]:
      check parseLine(name & lab, s, cadvisor = true)
      check s.kind == kind and s.container == "c" and s.value == 7.0
      check not parseLine(name & lab, s)                 # not in resource mode
    check parseLine("container_fs_reads_bytes_total" & dlab, s, cadvisor = true)
    check s.kind == kFsRead and s.device == "/dev/sda" and s.container == "c"
    check parseLine("container_fs_writes_bytes_total" & dlab, s, cadvisor = true)
    check s.kind == kFsWrite
    check parseLine("container_memory_rss" & lab, s, cadvisor = true)
    check s.device == ""                                  # the device does not stay from the last line
    check not parseLine("container_pressure_io_stalled_seconds_total" & lab, s, cadvisor = true)
    check not parseLine("container_memory_rssx" & lab, s, cadvisor = true)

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

  test "a series whose raw files are gone is still listed on the coarse level":
    # level 0 keeps one span, level 1 keeps everything: the old series survives only on level 1
    var lv = defaultLevels(10, 0, 0)
    lv[0].retentionSpans = 1
    var st = newStore(dir, 30, lv)
    var expected: seq[(int64, float64)]
    st.fill("old", base, base + 720, expected, skip = 1000)
    st.advanceTo(base + 3 * 720)
    st.fill("new", base + 3 * 720, base + 4 * 720 + 60, expected, skip = 1000)
    st.close()
    check st.deletedSegments >= 1
    check seriesKeys(dir, 0) == @["new"]
    check seriesKeys(dir, 1) == @["new", "old"]   # both spans are sealed into level 1
    # the bounds: the time of the old series, and a time after both
    # (a file is chosen whole: one level-1 file covers 8 h, so both series are in the file of that time)
    check seriesKeys(dir, 1, base * 10, (base + 719) * 10) == @["new", "old"]
    check seriesKeys(dir, 1, (base + 2880) * 10, high(int64)).len == 0
    # its old peak is read by the key that the listing gave
    check history(dir, "old", 1, 2).len > 0
    check history(dir, "old", 1, 2)[0][0] == base * 10

  test "late samples are counted, not stored":
    var st = newStore(dir, 30, levels)
    st.add("k3", base, 1.0)
    st.flush()
    st.add("k3", base + 1, 2.0)           # before the new window
    check st.late == 1
    st.close()

  test "after a restart the later copy of a window wins":
    var st = newStore(dir, 30, levels)
    st.add("x", base, 1.0)
    st.add("y", base, 5.0)
    st.flush()
    st.close()
    var st2 = newStore(dir, 30, levels)
    st2.add("y", base + 1, 6.0)           # same window as before the restart
    st2.add("y", base, 7.0)
    st2.flush()
    st2.close()
    check history(dir, "x") == @[(base * 10, 1.0)]
    check history(dir, "y") == @[(base * 10, 7.0), ((base + 1) * 10, 6.0)]
    check seriesKeys(dir) == @["x", "y"]

  test "a file is read with nothing else beside it":
    # format 2 keeps the keys in the files: no key log that a crash could
    # leave behind the data
    var st = newStore(dir, 30, levels)
    st.setOwners(@[("ns", "p", (kind: "Deployment", name: "web"))])
    st.add("pmem\x1fn1\x1fns\x1fp\x1f", base, 3.0)
    st.flush()
    st.close()
    let other = dir & "-alone"
    removeDir(other)
    createDir(other / "l0")
    for (k, first, path) in tableFiles(levelDir(dir, 0)):
      copyFile(path, other / "l0" / path.extractFilename)
    check history(other, "pmem\x1fn1\x1fns\x1fp\x1f") == @[(base * 10, 3.0)]
    check seriesKeys(other) == @["pmem\x1fn1\x1fns\x1fp\x1f"]
    check ownersIn(other, 0, low(int64), high(int64)).len == 1
    removeDir(other)

  test "advanceTo skips the empty windows and seals the spans that ended":
    var st = newStore(dir, 6, levels)
    for slot in base ..< base + 6: st.add("g", slot, float64(slot - base))
    st.advanceTo(base + 6)                 # the next window: one flush
    check st.flushes == 1 and st.window == base + 6
    st.add("g", base + 7, 7.0)
    st.advanceTo(base + 7)                 # inside the window: nothing
    check st.flushes == 1
    # five days later: one flush, not 72 000; the span of the data is sealed
    let later = base + 5 * 8640 + 3
    st.advanceTo(later)
    check st.flushes == 2
    check st.window == later - later mod 6
    check st.sealedSpans >= 1
    st.add("g", later, 1.0)
    st.flush()
    check history(dir, "g").len == 6 + 1 + 1
    check st.writeErrors == 0

  test "advanceTo does nothing before the first sample":
    var st = newStore(dir, 6, levels)
    st.advanceTo(base + 1000)
    check st.flushes == 0 and st.window == 0

  test "a data directory of format 1 is refused":
    createDir(dir)
    writeFile(dir / "keys.log", "")
    expect IOError:
      discard newStore(dir, 30, levels)

suite "checksums":
  let dir = getTempDir() / "ringstore-t-crc"
  let levels = defaultLevels(10, 0, 0)
  const base = 1_000_000'i64 * 2880

  setup:
    removeDir(dir)

  proc oneWindow(): string =
    ## A store with one window file of three series and an owner; its path.
    var st = newStore(dir, 30, levels)
    st.setOwners(@[("ns", "p", (kind: "Deployment", name: "web"))])
    for i in 0 ..< 3:
      st.add("pmem\x1fn1\x1fns\x1fp" & $i & "\x1f", base, float64(i))
    st.add("pmem\x1fn1\x1fns\x1fp\x1f", base + 1, 9.0)
    st.flush()
    st.close()
    for (k, first, path) in tableFiles(levelDir(dir, 0)): result = path

  proc flipAt(path: string, off: int64) =
    var data = readFile(path)
    let i = int(if off < 0: data.len + off else: off)
    data[i] = char(ord(data[i]) xor 0x20)
    writeFile(path, data)

  test "CRC-32C of the standard check string":
    check crc32c(cast[seq[byte]]("123456789")) == 0xE3069283'u32

  test "a good file passes the whole check":
    let p = oneWindow()
    var why = ""
    var bytes = 0'i64
    check verifyTable(p, why, bytes) == vOk
    check bytes == getFileSize(p)

  test "a flipped byte in any part of a file is found":
    # header, entries, index, keys, owners, footer: offsets from the layout
    let p = oneWindow()
    let size = getFileSize(p)
    let good = readFile(p)
    var t = openTable(p)
    var offs = @[8'i64, 30, 40]                          # first slot, digest, an entry
    var e: IdxEntry
    for x in t.entries:
      e = x
    t.close()
    let indexOff = int64(e.off) + int64(e.len)           # the index follows the entries
    offs.add indexOff + 2                                # a key hash
    offs.add indexOff + 4 * 24 + 5                       # a key
    offs.add size - 56 - 3                               # the owner table
    offs.add size - 56 + 1                               # the footer
    for off in offs:
      writeFile(p, good)
      flipAt(p, off)
      var why = ""
      var bytes = 0'i64
      check verifyTable(p, why, bytes) == vCorrupt
      check why.len > 0
    writeFile(p, good)

  test "a corrupt file is left out of reads and moved aside by the scrub":
    let p = oneWindow()
    flipAt(p, 40)                                        # in the first entry
    var bad = 0
    for pod in ["p0", "p1", "p2", "p"]:
      if history(dir, "pmem\x1fn1\x1fns\x1f" & pod & "\x1f").len == 0: inc bad
    check bad == 1                       # that series is left out, not read wrong
    var st = newStore(dir, 30, levels)
    st.scrub()
    check st.corruptFiles == 1
    check st.quarantined == @[p]
    check fileExists(p & ".bad") and not fileExists(p)
    check seriesKeys(dir).len == 0
    st.scrub()                                           # nothing left to check
    check st.corruptFiles == 1

  test "sealing moves a corrupt window aside and keeps the others":
    var st = newStore(dir, 6, levels)
    for slot in base ..< base + 18:                      # three windows
      st.add("a", slot, float64(slot - base))
      if (slot + 1) mod 6 == 0: st.flush()
    var paths: seq[string]
    for (k, first, path) in tableFiles(levelDir(dir, 0)): paths.add path
    check paths.len == 3
    flipAt(paths[1], 40)
    st.maintain((base + 720) * 10)                       # the span is over
    check st.corruptFiles == 1 and st.sealedSpans == 1
    check fileExists(paths[1] & ".bad")
    check history(dir, "a").len == 12                    # windows 1 and 3
    st.close()

  test "the index and keys of a file in the making go through side files that are gone at the end":
    var st = newStore(dir, 6, levels)
    for slot in base ..< base + 18:
      for k in 0 ..< 50: st.add("series-" & $k, slot, float64(slot - base + k))
      if (slot + 1) mod 6 == 0: st.flush()
    st.maintain((base + 720) * 10)                       # the span is sealed
    check st.sealedSpans == 1
    for li in 0 .. 1:
      for kind, path in walkDir(levelDir(dir, li)):
        check not (path.endsWith(".tmp") or path.endsWith(".tmp.i") or path.endsWith(".tmp.k"))
    check seriesKeys(dir, 0).len == 50
    check history(dir, "series-7").len == 18
    st.close()
    # what a crash left is removed when the store opens
    for ext in [".tmp", ".tmp.i", ".tmp.k"]:
      writeFile(levelDir(dir, 0) / ("w-1-x.rw" & ext), "half")
    var st2 = newStore(dir, 6, levels)
    for ext in [".tmp", ".tmp.i", ".tmp.k"]:
      check not fileExists(levelDir(dir, 0) / ("w-1-x.rw" & ext))
    check seriesKeys(dir, 0).len == 50                   # the good files stay
    st2.close()

junit.close()
