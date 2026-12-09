## Readiness: the state of a replica as a plain value (ready.nim), and the
## count of recent units in the repair queue. Results: build/t_ready.xml
## (JUnit).

import std/[streams, unittest]
import ringstore/[ready, repair]

let junit = newJUnitOutputFormatter(newFileStream("build/t_ready.xml", fmWrite))
addOutputFormatter(junit)

const t0 = 1_000_000.0

proc fresh(repairing: bool): Readiness =
  Readiness(startedAt: t0, grace: 180, step: 10, repairing: repairing)

suite "readiness":
  test "without peers a replica is caught up at once, ready after a good round":
    var r = fresh(false)
    r.update(t0, 0)
    check r.state(t0) == nrNoRound
    r.lastRoundOk = t0 + 10
    check r.state(t0 + 10) == nrReady

  test "with peers it waits for a pass and for the recent queue to be empty":
    var r = fresh(true)
    r.lastRoundOk = t0 + 10
    r.update(t0 + 10, 0)                      # no pass yet
    check r.state(t0 + 10) == nrCatchingUp
    r.passDone = true
    r.passOk = true
    r.update(t0 + 20, 3)                      # three recent units queued
    check r.state(t0 + 20) == nrCatchingUp
    r.update(t0 + 30, 0)
    check r.state(t0 + 30) == nrReady

  test "a peer that does not answer holds it back until the grace is over":
    var r = fresh(true)
    r.lastRoundOk = t0 + 10
    r.passDone = true
    r.passOk = false
    r.update(t0 + 100, 0)
    check r.state(t0 + 100) == nrCatchingUp
    r.lastRoundOk = t0 + 179
    r.update(t0 + 179, 0)
    check r.state(t0 + 179) == nrCatchingUp
    r.lastRoundOk = t0 + 180
    r.update(t0 + 180, 0)
    check r.state(t0 + 180) == nrReady

  test "the grace does not let a replica with a recent queue through":
    var r = fresh(true)
    r.lastRoundOk = t0 + 500
    r.passDone = true
    r.passOk = false
    r.update(t0 + 500, 2)
    check r.state(t0 + 500) == nrCatchingUp

  test "caught up is kept when a gap opens later":
    var r = fresh(true)
    r.lastRoundOk = t0 + 10
    r.passDone = true
    r.passOk = true
    r.update(t0 + 10, 0)
    r.update(t0 + 20, 7)                      # new units queued
    r.lastRoundOk = t0 + 20
    check r.state(t0 + 20) == nrReady

  test "stale scraping makes it not ready, a good round brings it back":
    var r = fresh(false)
    r.update(t0, 0)
    r.lastRoundOk = t0 + 10
    check r.state(t0 + 40) == nrReady          # exactly 3 steps
    check r.state(t0 + 41) == nrStale
    r.lastRoundOk = t0 + 45
    check r.state(t0 + 46) == nrReady

  test "a wrong clock makes it not ready, whatever else is true":
    var r = fresh(false)
    r.update(t0, 0)
    r.lastRoundOk = t0 + 10
    check r.state(t0 + 10) == nrReady
    r.clockOff = true
    check r.state(t0 + 10) == nrClock
    r.clockOff = false
    check r.state(t0 + 10) == nrReady

  test "every state has its own text, and ready is 0":
    check int(nrReady) == 0
    check nrReady.text == "ready"
    var seen: seq[string]
    for n in NotReady:
      check n.text notin seen
      seen.add n.text

suite "recent queue":
  test "only units that end within the window count":
    var r: RepairState
    # step 10: unit 1: slots 0..719 end at 7200 s; unit 2: 720..725 end at 7260 s
    r.queue = @[("p", 0'i64, 720, 1'u64), ("p", 720'i64, 6, 1'u64), ("p", 726'i64, 6, 1'u64)]
    check r.recentQueued(7300, 100, 10) == 3 - 1    # from 7200: the first ends at 7200, not after
    check r.recentQueued(7300, 1000, 10) == 3
    check r.recentQueued(100_000, 600, 10) == 0

junit.close()
quit(if programResult == 0: 0 else: 1)
