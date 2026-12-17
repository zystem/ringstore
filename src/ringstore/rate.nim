## Rates of CPU counters: the cores a container used between two kubelet observations (docs/read-api.md, signal
## `crate`). A rate is the increase of the counter over the increase of the kubelet's own timestamp, so a value that
## cAdvisor repeated in two scrape rounds gives no rate (and not a zero followed by a double). Nothing is invented:
## the first value of a series, a repeated or older timestamp, a counter that went down (a restart or a new
## instance) and a gap longer than `maxGapMs` give no rate, and the slot stays empty. The state is one small record
## per series, found by the FNV-1a hash of its key (a collision is 2^-64 per pair and costs one skipped rate).
## No I/O.

import std/tables

type
  Prev = object
    tsMs: int64
    value: float64
    seen: int64          ## the scrape round (slot) of the last value
  Rater* = object
    prev: Table[uint64, Prev]
    maxGapMs: int64
    repeated*: int       ## the same observation again: no rate, the slot stays empty (counted since the start)

proc newRater*(maxGapSeconds: int): Rater =
  Rater(prev: initTable[uint64, Prev](), maxGapMs: int64(maxGapSeconds) * 1000)

proc len*(r: Rater): int = r.prev.len

proc rate*(r: var Rater, key: uint64, tsMs: int64, value: float64, round: int64,
           cores: var float64): bool =
  ## True and the rate in `cores` when this value follows an earlier one of the same series closely enough.
  if tsMs <= 0: return false                 # no timestamp: nothing to divide by
  var p = r.prev.getOrDefault(key, Prev(tsMs: 0))
  var ok = false
  if p.tsMs > 0:
    if tsMs == p.tsMs:                       # the same observation again: keep the first, no rate
      r.prev[key] = Prev(tsMs: p.tsMs, value: p.value, seen: round)
      inc r.repeated
      return false
    if tsMs > p.tsMs and tsMs - p.tsMs <= r.maxGapMs and value >= p.value:
      cores = (value - p.value) / (float64(tsMs - p.tsMs) / 1000.0)
      ok = true
  r.prev[key] = Prev(tsMs: tsMs, value: value, seen: round)   # also after a reset or a gap: the new base
  ok

proc sweep*(r: var Rater, round: int64, keepRounds: int64) =
  ## Forgets the series that were not seen for `keepRounds` rounds (a pod that ended).
  var gone: seq[uint64]
  for k, p in r.prev:
    if round - p.seen > keepRounds: gone.add k
  for k in gone: r.prev.del k
