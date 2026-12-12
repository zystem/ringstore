## The count of occupied slots in a coarse window, and the avg that is weighted by it (docs/read-api.md,
## docs/recommendation-data-audit.md finding 3). `include` gives the test the private procs of the store, to
## write a file in the format from before the count (four blocks). Results: build/t_count.xml (JUnit).

import std/[os, streams, unittest]
include ringstore/store

let junit = newJUnitOutputFormatter(newFileStream("build/t_count.xml", fmWrite))
addOutputFormatter(junit)

suite "count":
  let dir = getTempDir() / "ringstore-t-count"
  const base = 1_000_000'i64 * 2880       # raw slot at the start of a level-1 span
  # three levels: 10 s, 30 s, 90 s (a level-2 span holds two level-1 spans)
  let levels = @[LevelSpec(step: 10, spanSlots: 720), LevelSpec(step: 30, spanSlots: 960),
                 LevelSpec(step: 90, spanSlots: 640)]

  setup:
    removeDir(dir)

  proc feed(st: var Store, key: string, vals: openArray[(int64, float64)]) =
    for (slot, v) in vals:
      st.add(key, base + slot, v)
    st.flush()

  test "a level-1 window counts its occupied slots; level 0 and a missing block answer nothing":
    var st = newStore(dir, 30, levels)
    st.feed("a", [(0'i64, 1.0), (1, 2.0), (2, 4.0), (3, 8.0), (5, 16.0)])   # window 0: 3 slots, window 1: 2
    st.advanceTo(base + 2880 + 30)
    st.close()
    check history(dir, "a", 1, 4) == @[(base * 10, 3.0), ((base + 3) * 10, 2.0)]
    check history(dir, "a", 1, 3) == @[(base * 10, 7.0 / 3.0), ((base + 3) * 10, 12.0)]
    check history(dir, "a", 0, CountAgg).len == 0          # level 0: no count
    check history(dir, "a", 0, 0).len == 5

  test "the avg of a third level is weighted by the counts: 0 and 9, 9, 9 give 6.75, not 4.5":
    var st = newStore(dir, 30, levels)
    st.feed("w", [(0'i64, 0.0), (3, 9.0), (4, 9.0), (5, 9.0)])
    st.advanceTo(base + 2 * 2880 + 30)       # two level-1 spans over: level 2 gets its window
    st.close()
    check history(dir, "w", 1, 4) == @[(base * 10, 1.0), ((base + 3) * 10, 3.0)]
    # level 2 slot 0 covers level-1 slots 0, 1, 2: counts 1, 3 and an empty slot
    check history(dir, "w", 2, 4) == @[(base * 10, 4.0)]
    check history(dir, "w", 2, 3) == @[(base * 10, 6.75)]
    check history(dir, "w", 2, 1) == @[(base * 10, 0.0)]
    check history(dir, "w", 2, 2) == @[(base * 10, 9.0)]

  test "a file from before the count: no count block answers nothing, and the avg above it is a plain mean":
    # four level-1 windows of one level-1 span, four blocks each, as 0.1.x wrote them
    createDir(levelDir(dir, 1))
    let first1 = base div 3
    let key = "old"
    for w in 0 ..< 4:
      var tw = beginTable(levelDir(dir, 1) / ("w-" & $(first1 + w * 240) & "-" & stamp() & ".rw"), WinMagic,
                          first1 + w * 240, 30, 240)
      var pres = newSeq[bool](240)
      if w == 0: pres[0] = true; pres[1] = true
      let last = if w == 0: @[1.0, 5.0] else: newSeq[float64]()
      let blocks = if w == 0:
                     @[encodeBlock(pres, last), encodeBlock(pres, @[1.0, 5.0]), encodeBlock(pres, @[1.0, 5.0]),
                       encodeBlock(pres, @[1.0, 5.0])]
                   else: newSeq[seq[byte]]()
      if w == 0:
        tw.addEntry(keyHash(key), key, packEntry(blocks))
        tw.digest += seriesDigest(keyHash(key), presenceBits(pres))
      tw.setOwners(initTable[string, Owner]())
      var written = 0'i64
      check tw.endTable("RSWE", written)
    check history(dir, key, 1, 3).len == 2
    check history(dir, key, 1, CountAgg).len == 0            # unknown, not zero
    var st = newStore(dir, 30, levels)
    st.maintain((base + 2 * 2880) * 10)                       # seals the level-1 span
    st.close()
    check history(dir, key, 2, 3) == @[(base * 10, 3.0)]      # (1 + 5) / 2 with no weights
    check history(dir, key, 2, CountAgg).len == 0             # still unknown one level up

junit.close()
removeDir(getTempDir() / "ringstore-t-count")
quit(if programResult == 0: 0 else: 1)
