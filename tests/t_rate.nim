## Rates of CPU counters (src/ringstore/rate.nim): what gives a rate and what leaves the slot empty.
## Results: build/t_rate.xml (JUnit).

import std/[streams, unittest]
import ringstore/rate

let junit = newJUnitOutputFormatter(newFileStream("build/t_rate.xml", fmWrite))
addOutputFormatter(junit)

suite "rate":
  const k = 42'u64
  var cores: float64

  test "the first value gives no rate, the next one does: cores = increase / kubelet seconds":
    var r = newRater(30)
    check not r.rate(k, 1_000_000, 10.0, 1, cores)
    check r.rate(k, 1_010_000, 12.5, 2, cores)
    check cores == 0.25                       # 2.5 CPU-seconds in 10 s
    check r.rate(k, 1_020_000, 12.5, 3, cores)
    check cores == 0.0                        # an idle container is a rate of zero, not a gap

  test "a repeated observation gives no rate and does not double the next one":
    var r = newRater(30)
    discard r.rate(k, 1_000_000, 10.0, 1, cores)
    check not r.rate(k, 1_000_000, 10.0, 2, cores)     # cAdvisor repeated its value
    check r.rate(k, 1_020_000, 12.0, 3, cores)         # 2 s over the 20 s since the first observation
    check cores == 0.1
    check r.repeated == 1                              # counted, for the stats line

  test "a counter that went down is a restart: no rate, and the new value is the base":
    var r = newRater(30)
    discard r.rate(k, 1_000_000, 500.0, 1, cores)
    check not r.rate(k, 1_010_000, 3.0, 2, cores)
    check r.rate(k, 1_020_000, 4.0, 3, cores)
    check cores == 0.1

  test "a gap longer than the limit gives no rate; an older timestamp too":
    var r = newRater(30)
    discard r.rate(k, 1_000_000, 10.0, 1, cores)
    check not r.rate(k, 1_031_000, 40.0, 2, cores)     # 31 s: an average that would hide a burst
    check r.rate(k, 1_041_000, 41.0, 3, cores)         # the new base is the value after the gap
    check not r.rate(k, 1_000_000, 50.0, 4, cores)     # the clock went back
    check not r.rate(k, 0, 60.0, 5, cores)             # no timestamp

  test "series are independent, and the ones not seen for a while are forgotten":
    var r = newRater(30)
    discard r.rate(1'u64, 1_000_000, 1.0, 1, cores)
    discard r.rate(2'u64, 1_000_000, 100.0, 1, cores)
    check r.rate(1'u64, 1_010_000, 2.0, 2, cores)
    check cores == 0.1
    check r.len == 2
    r.sweep(100, 10)
    check r.len == 0
    check not r.rate(1'u64, 1_020_000, 3.0, 101, cores)   # forgotten: a first value again

junit.close()
quit(if programResult == 0: 0 else: 1)
