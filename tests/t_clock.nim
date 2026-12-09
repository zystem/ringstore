## The clock check (clock.nim): HTTP dates, and the error of our clock from
## the last cluster time seen plus the monotonic time since. Results:
## build/t_clock.xml (JUnit).

import std/[monotimes, streams, times, unittest]
import ringstore/clock

let junit = newJUnitOutputFormatter(newFileStream("build/t_clock.xml", fmWrite))
addOutputFormatter(junit)

suite "http date":
  test "a date of the standard form":
    check parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT") == 784111777
    check parseHttpDate("Thu, 01 Jan 1970 00:00:01 GMT") == 1

  test "anything else is 0":
    check parseHttpDate("") == 0
    check parseHttpDate("yesterday") == 0
    check parseHttpDate("Sunday, 06-Nov-94 08:49:37 GMT") == 0     # the old form
    check parseHttpDate("Sun, 31 Feb 1994 08:49:37 GMT") == 0

suite "clock error":
  let m0 = getMonoTime()
  let d0 = 1_800_000_000'i64

  test "no response seen: no error":
    check ClockRef().error(1e9, m0) == 0

  test "our clock agrees: the error is only the resolution of the date":
    let r = ClockRef(date: d0, mono: m0)
    let e = r.error(float(d0) + 10.4, m0 + initDuration(seconds = 10))
    check abs(e - 0.4) < 1e-6

  test "a step forward and a step back of our clock are seen":
    let r = ClockRef(date: d0, mono: m0)
    let later = m0 + initDuration(seconds = 10)
    check abs(r.error(float(d0) + 10 + 3600, later) - 3600) < 1e-6
    check abs(r.error(float(d0) + 10 - 86400, later) + 86400) < 1e-6

  test "a pause of the process is not an error":
    # the monotonic clock goes on while the process is stopped: an hour
    # later both clocks show an hour more
    let r = ClockRef(date: d0, mono: m0)
    let e = r.error(float(d0) + 3600.2, m0 + initDuration(hours = 1))
    check abs(e - 0.2) < 1e-6

  test "the limit: beyond it in either direction, 0 means no check":
    check off(61, 60) and off(-61, 60)
    check not off(60, 60) and not off(-3, 60)
    check not off(1e9, 0) and not off(1e9, -1)

  test "note keeps the last good date and ignores a bad one":
    var r: ClockRef
    r.note("Sun, 06 Nov 1994 08:49:37 GMT")
    check r.date == 784111777
    let at = r.mono
    r.note("garbage")
    check r.date == 784111777 and r.mono == at

junit.close()
quit(if programResult == 0: 0 else: 1)
