## Is our clock right? Samples are put into slots by the time of the scrape
## round on OUR clock (not by the kubelet's timestamps, so a node with a
## wrong clock cannot misplace data). A wrong clock of ours would put data
## in the wrong files, and a clock that jumped ahead would make retention
## delete good data. So the clock is checked against the cluster's: every
## response of the API server carries a `Date` header. The cluster's time
## now is that date plus the monotonic time since the response arrived
## (the monotonic clock does not follow a step of the wall clock; it does
## follow a pause of the process). The difference to our wall clock is the
## error of our clock. The date has a resolution of a second, so a limit of
## a few seconds or less is not meaningful: the default is 60 s.

import std/[monotimes, times]

proc parseHttpDate*(value: string): int64 =
  ## Unix seconds of an HTTP date ("Sun, 06 Nov 1994 08:49:37 GMT"); 0 when
  ## it is not one.
  try:
    parse(value, "ddd, dd MMM yyyy HH:mm:ss 'GMT'", utc()).toTime.toUnix
  except TimeParseError, ValueError:
    0

type ClockRef* = object
  ## The last cluster time seen.
  date*: int64              ## unix seconds from the Date header, 0 = none yet
  mono*: MonoTime           ## when it arrived

proc note*(r: var ClockRef, header: string) =
  ## Remembers the Date header of a response that just arrived.
  let d = parseHttpDate(header)
  if d > 0:
    r.date = d
    r.mono = getMonoTime()

proc error*(r: ClockRef, wallNow: float, monoNow: MonoTime): float =
  ## Our wall clock minus the cluster's, in seconds (positive: ours is
  ## ahead); 0 when no response has been seen yet.
  if r.date == 0: return 0
  let elapsed = float((monoNow - r.mono).inNanoseconds) / 1e9
  wallNow - (float(r.date) + elapsed)

proc off*(err, limit: float): bool =
  ## Is the error beyond the limit? A limit of 0 or less never is.
  limit > 0 and abs(err) > limit
