## The last two values of the series that metrics.k8s.io needs, shared between
## the scraping loop (writes, once per round) and the thread of the metrics API
## (reads). The read API of the store sees only windows that are on disk, up to
## a minute and a step behind; this is the one place where the two threads
## share memory. Every access holds the lock, and what leaves is a copy.
##
## Kept: container and node CPU (a counter of seconds) and memory (a gauge).
## The pod series (pcpu, pmem) are not needed: a pod is the sum of its
## containers in the API's answer.

import std/[locks, tables]

type
  Entry* = object
    key*: string                 ## kind, node, namespace, pod, container, fields by 0x1f
    ts*, prevTs*: int64          ## milliseconds, the kubelet's own time of the value; prevTs = 0: only one value is known
    value*, prevValue*: float64
  Snapshot* = object
    lock: Lock
    index: Table[string, int]
    items: seq[Entry]
    labels: Table[string, string]   ## "namespace \x1f pod" -> packed labels (selector.nim); only when the API is on
    labelsSet: bool                 ## a listing of pods has been stored

var shared*: Snapshot            ## the one the scraping loop writes and the metrics API reads

proc init*(s: var Snapshot) =
  initLock(s.lock)
  s.index = initTable[string, int]()
  s.items = @[]
  s.labels = initTable[string, string]()

proc wanted(key: string): bool =
  key.len > 4 and key[4] == '\x1f' and
    (key[0 ..< 4] == "ccpu" or key[0 ..< 4] == "cmem" or
     key[0 ..< 4] == "ncpu" or key[0 ..< 4] == "nmem")

proc record*(s: var Snapshot, key: string, ts: int64, value: float64) =
  ## The value of a series at `ts` (milliseconds). The kubelet refreshes its
  ## numbers about every 10 to 15 s, so two scrapes can see the same value
  ## with the same time: only a newer time pushes the last value to the
  ## previous one (the rate is taken between times the kubelet itself gave).
  ## The same time changes nothing; an older one is ignored.
  if not wanted(key): return
  withLock s.lock:
    let i = s.index.getOrDefault(key, -1)
    if i < 0:
      s.index[key] = s.items.len
      s.items.add Entry(key: key, ts: ts, value: value)
    elif ts > s.items[i].ts:
      s.items[i].prevTs = s.items[i].ts
      s.items[i].prevValue = s.items[i].value
      s.items[i].ts = ts
      s.items[i].value = value

proc prune*(s: var Snapshot, minTs: int64) =
  ## Forgets the series whose last value is older than `minTs` (pods that
  ## are gone), so the snapshot does not grow for ever.
  withLock s.lock:
    var kept: seq[Entry]
    for e in s.items:
      if e.ts >= minTs: kept.add e
    if kept.len == s.items.len: return
    s.items = kept
    s.index.clear()
    for i, e in s.items: s.index[e.key] = i

proc copyAll*(s: var Snapshot): seq[Entry] =
  withLock s.lock:
    result = s.items

proc len*(s: var Snapshot): int =
  withLock s.lock:
    result = s.items.len

# ---------------------------------------------------------------- labels of pods

proc setLabels*(s: var Snapshot, labels: sink Table[string, string]) =
  ## Replaces the labels of all pods with a complete listing's.
  withLock s.lock:
    s.labels = labels
    s.labelsSet = true

proc podLabels*(s: var Snapshot, ns, pod: string, labels: var string): bool =
  ## The packed labels of a pod; false when no listing has the pod.
  withLock s.lock:
    result = s.labels.hasKey(ns & '\x1f' & pod)
    if result: labels = s.labels[ns & '\x1f' & pod]

proc knowsPod*(s: var Snapshot, ns, pod: string): bool =
  withLock s.lock:
    result = s.labels.hasKey(ns & '\x1f' & pod)
