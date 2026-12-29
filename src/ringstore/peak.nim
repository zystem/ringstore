## Peak of memory by phase.
##
## `VmHWM` of /proc/self/status is the highest size the process ever had; it
## does not say what was running. A `PeakMeter` writes 5 to /proc/self/clear_refs
## (which resets VmHWM to the current size) before a phase and reads VmHWM after
## it: the difference to the size before is the rise of the peak in that phase,
## and the largest rise of each phase is kept. The highest VmHWM seen before a
## reset is kept too, so `hwm` still is the peak of the whole run.
##
## The rise is for the whole process: another thread that allocates at the same
## time (the server, the events thread) is counted in it. A phase that runs
## in the main thread alone is the cleaner number. When clear_refs cannot be
## written (a read-only /proc), no phase is measured and `rise` says -1.

import std/[strutils]

type
  Phase* = enum
    phRound = "round"            ## one scrape of every node
    phWindow = "window"          ## writing the head window file
    phSeal = "seal"              ## sealing finished spans, deleting old files
    phScrub = "scrub"            ## checking files
    phRepairPlan = "repair_plan" ## asking the peers for their units, the events repair
    phRepairWork = "repair_work" ## repairing one unit
  PeakMeter* = object
    off: bool                    ## clear_refs cannot be written
    carried: int                 ## highest VmHWM seen before a reset, KiB
    peaks: array[Phase, int]     ## largest rise of each phase, KiB
    depth: int                   ## phases running inside one another (two levels at most)
    outerHwm: int                ## the highest VmHWM the outer phase saw, KiB

proc statusKib*(field: string): int =
  ## kB value of a field in /proc/self/status (VmRSS, VmHWM, ...); 0 when not there.
  try:
    for line in lines("/proc/self/status"):
      if line.startsWith(field & ":"):
        return parseInt(line.split(':')[1].strip.split(' ')[0])
  except IOError, ValueError:
    return 0

proc hwm*(m: PeakMeter): int =
  ## The peak of the whole run, KiB.
  max(m.carried, statusKib("VmHWM"))

proc rise*(m: PeakMeter, p: Phase): int =
  ## Largest rise of the peak in a phase, KiB; -1 when phases cannot be measured.
  if m.off: -1 else: m.peaks[p]

proc begin*(m: var PeakMeter): int =
  ## Starts a phase: remembers the peak so far, resets it, returns the size now.
  if m.off: return 0
  let h = statusKib("VmHWM")
  m.carried = max(m.carried, h)
  if m.depth == 0: m.outerHwm = 0
  else: m.outerHwm = max(m.outerHwm, h)     # the part of the outer phase before this one
  inc m.depth
  try:
    writeFile("/proc/self/clear_refs", "5")
  except IOError:
    m.off = true
    dec m.depth
    return 0
  statusKib("VmRSS")

proc finish*(m: var PeakMeter, p: Phase, before: int) =
  if m.off: return
  dec m.depth
  let h = statusKib("VmHWM")
  # the outer phase also saw what the inner ones saw, which reset the peak under it
  let top = if m.depth == 0: max(h, m.outerHwm) else: h
  m.peaks[p] = max(m.peaks[p], top - before)
  if m.depth > 0: m.outerHwm = max(m.outerHwm, h)

template measure*(m: var PeakMeter, p: Phase, body: untyped) =
  ## Runs `body` and records the rise of the peak in it, also when it raises.
  let before = m.begin()
  try:
    body
  finally:
    m.finish(p, before)
