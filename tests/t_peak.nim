## The peak of memory by phase (src/ringstore/peak.nim).
## Results: build/t_peak.xml (JUnit).

import std/[streams, unittest]
import ringstore/peak

let junit = newJUnitOutputFormatter(newFileStream("build/t_peak.xml", fmWrite))
addOutputFormatter(junit)

const MiB = 1 shl 20

var kept: seq[seq[byte]]    ## never freed: the allocator would keep a freed block and the next grab would cost no new memory

proc grab(mib: int): int =
  ## Takes and touches `mib` MiB more; gives back something that depends on it.
  var b = newSeq[byte](mib * MiB)
  for i in countup(0, b.high, 4096): b[i] = 1
  let n = b.len
  kept.add move(b)         # moved, not copied: a copy would leave a freed block for the next grab
  n

suite "peak meter":
  test "a phase that takes memory shows its rise; one that takes none shows about nothing":
    var m: PeakMeter
    var sink = 0
    m.measure(phWindow):
      sink += grab(32)
    m.measure(phScrub):
      sink += 1
    if m.rise(phWindow) < 0: skip()       # a read-only /proc: said below
    check m.rise(phWindow) >= 28 * 1024   # 32 MiB, in KiB, with some slack
    check m.rise(phScrub) < 2 * 1024
    check m.rise(phSeal) == 0             # never run
    check sink > 0

  test "the highest peak of the run survives the reset of the next phase":
    var m: PeakMeter
    var sink = 0
    m.measure(phWindow):
      sink += grab(32)
    let high = m.hwm
    m.measure(phScrub):
      sink += 1
    check m.hwm >= high
    check m.hwm >= 28 * 1024
    check sink > 0

  test "a phase inside another one counts for both":
    var m: PeakMeter
    var sink = 0
    m.measure(phRepairWork):
      sink += grab(24)
      m.measure(phSeal):
        sink += grab(8)
    check m.rise(phSeal) >= 6 * 1024
    check m.rise(phRepairWork) >= 20 * 1024
    check m.rise(phRepairWork) >= m.rise(phSeal)
    check sink > 0

  test "a phase that raises is still recorded":
    var m: PeakMeter
    var sink = 0
    try:
      m.measure(phRound):
        sink += grab(16)
        raise newException(ValueError, "x")
    except ValueError:
      discard
    check m.rise(phRound) >= 12 * 1024
    check sink > 0

junit.close()
quit(if programResult == 0: 0 else: 1)
