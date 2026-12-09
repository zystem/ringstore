## Owners of pods: which workload a pod belonged to. A pod that is gone is no
## longer in the API, so its owner is kept with the data: every window file
## and sealed segment has an owner table of the pods it holds series of (see
## store.nim, the owner section). Replica repair carries the tables like the
## slots, and they are deleted with the data that needs them.
##
## kind is the workload: Deployment (from a ReplicaSet whose name ends with
## the pod's pod-template-hash), StatefulSet, DaemonSet, ReplicaSet, Job,
## Node (a static pod) or another controller's kind; "Pod" for a pod without a
## controller. A pod whose owner was never listed has no record.
##
## Table encoding: records sorted by pod, each u16 length and
## "namespace \x1f pod \x1f kind \x1f name". Little endian.

import std/[algorithm, json, strutils, tables]

type
  Owner* = tuple[kind, name: string]
  OwnerTable* = Table[string, Owner]   ## "namespace \x1f pod" -> owner

proc podKey*(ns, pod: string): string = ns & '\x1f' & pod

proc ownerRecord*(pk: string, o: Owner): string = pk & '\x1f' & o.kind & '\x1f' & o.name

proc encodeOwners*(t: OwnerTable): seq[byte] =
  var keys: seq[string]
  for k in t.keys: keys.add k
  keys.sort()
  for k in keys:
    let rec = ownerRecord(k, t[k])
    if rec.len > 0xffff: continue
    result.add byte(rec.len and 0xff)
    result.add byte(rec.len shr 8)
    for c in rec: result.add byte(c)

proc decodeOwners*(data: openArray[byte], t: var OwnerTable) =
  ## Adds the records to `t`; a pod already in `t` keeps its owner (a pod
  ## has one owner, so the first record is as good as any). Raises
  ## ValueError on a short or malformed table.
  var p = 0
  while p < data.len:
    if p + 2 > data.len: raise newException(ValueError, "short owner table")
    let n = int(data[p]) or (int(data[p + 1]) shl 8)
    if p + 2 + n > data.len: raise newException(ValueError, "short owner record")
    var rec = newString(n)
    for i in 0 ..< n: rec[i] = char(data[p + 2 + i])
    let f = rec.split('\x1f')
    if f.len != 4: raise newException(ValueError, "bad owner record")
    let k = podKey(f[0], f[1])
    if k notin t: t[k] = (f[2], f[3])
    p += 2 + n

proc ownerOf*(meta: JsonNode): Owner =
  ## The workload of a pod from its metadata (ownerReferences and labels).
  var kind, name: string
  for r in meta{"ownerReferences"}.getElems:
    if r{"controller"}.getBool:
      kind = r{"kind"}.getStr
      name = r{"name"}.getStr
  if kind.len == 0: return ("Pod", meta{"name"}.getStr)
  if kind == "ReplicaSet":
    let h = meta{"labels", "pod-template-hash"}.getStr
    if h.len > 0 and name.endsWith("-" & h):
      return ("Deployment", name[0 ..< name.len - h.len - 1])
  (kind, name)
