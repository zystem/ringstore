## When is a replica ready to answer? A replica that has just started has
## gaps (the time it was down), and a Service that sends reads to it would
## show them. It is ready when
##
##   1. it has caught up with its peers: at least one repair pass ran, and
##      no unit that ends within the last `window` seconds is still queued
##      for repair. Peers that do not answer do not hold it back for ever:
##      after `grace` seconds from the start it counts as caught up when
##      nothing recent is queued. With no peers (repair off, or a peer name
##      that resolves to nobody else) it is caught up at once;
##   2. and it scrapes: the last good round (more than half of the nodes
##      answered) is not older than 3 steps;
##   3. and its clock agrees with the cluster's (clock.nim); while it does
##      not, nothing is stored.
##
## Caught up is kept once reached: a gap that opens later is repaired within
## about a minute (repair.md), and does not take the replica out of service.
## The state is a plain value, so it is tested without a clock or a network.

type
  NotReady* = enum
    nrReady = 0           ## 0 = ready: the value the server starts with
    nrCatchingUp = 1
    nrNoRound = 2
    nrStale = 3
    nrClock = 4
  Readiness* = object
    clockOff*: bool       ## our clock differs from the cluster's (clock.nim)
    startedAt*: float     ## epoch seconds
    grace*: float         ## seconds a peer that does not answer is waited for
    step*: int            ## seconds
    repairing*: bool      ## repair is on (peers are configured)
    passDone*: bool       ## a repair pass ran
    passOk*: bool         ## ... and every peer answered
    caughtUp*: bool
    lastRoundOk*: float   ## epoch seconds of the last good round, 0 = none

proc update*(r: var Readiness, now: float, recentQueued: int) =
  ## Call after every step with the number of queued units that end within
  ## the window (repair.recentQueued).
  if r.caughtUp: return
  if not r.repairing:
    r.caughtUp = true
  elif r.passDone and recentQueued == 0 and (r.passOk or now - r.startedAt >= r.grace):
    r.caughtUp = true

proc state*(r: Readiness, now: float): NotReady =
  if r.clockOff: return nrClock
  if not r.caughtUp: return nrCatchingUp
  if r.lastRoundOk == 0: return nrNoRound
  if now - r.lastRoundOk > float(3 * r.step): return nrStale
  nrReady

proc text*(n: NotReady): string =
  case n
  of nrReady: "ready"
  of nrCatchingUp: "not ready: catching up with the peers"
  of nrNoRound: "not ready: no good scrape round yet"
  of nrStale: "not ready: the last good scrape round is older than 3 steps"
  of nrClock: "not ready: our clock differs from the cluster's, nothing is stored"
