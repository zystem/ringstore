## The read API as an aggregated Kubernetes API (docs/read-api.md): the same answers as `GET /v1/...` on the
## replica port, under the group `ringstore.zystem.io`, so that the API server authenticates and authorizes the
## reader (a kubeconfig and an RBAC role are enough) and calls the replica with the certificate of the front
## proxy. No I/O here: the path goes in, the route comes out, and the discovery documents are constants. The
## listener is in server.nim (`handleApi`).
##
##   GET /apis/ringstore.zystem.io/v1alpha1/series      the keys of the series     (verb list on `series`)
##   GET .../ranges?key=K&from=&to=&level=&agg=         the values of a series     (list on `ranges`)
##   GET .../workloads?namespace=&kind=&name=&metric=   the lanes of a workload    (list on `workloads`)
##   GET .../nodes?node=&metric=                        a node, or the lanes of its pods (list on `nodes`)
##   GET .../events?kind=&reason=&namespace=&from=&to=  the terminations of containers (list on `events`)
##
## The bodies are the text of the replica API (one line per key or value), not JSON; errors are a Status.

const
  ReadGroup* = "ringstore.zystem.io"
  ReadVersion* = "v1alpha1"
  ReadBase* = "/apis/" & ReadGroup & "/" & ReadVersion

type ReadRoute* = enum
  rrNone, rrGroup, rrResources, rrSeries, rrRanges, rrWorkloads, rrNodes, rrEvents

proc parseReadRoute*(path: string): ReadRoute =
  ## Which answer a path asks for; rrNone for a path that is not of this group.
  case path
  of "/apis/" & ReadGroup: rrGroup
  of ReadBase, ReadBase & "/": rrResources
  of ReadBase & "/series": rrSeries
  of ReadBase & "/ranges": rrRanges
  of ReadBase & "/workloads": rrWorkloads
  of ReadBase & "/nodes": rrNodes
  of ReadBase & "/events": rrEvents
  else: rrNone

proc isReadPath*(path: string): bool =
  ## True for any path under the group, found or not, so that a wrong one is a 404 of this group.
  path == "/apis/" & ReadGroup or path == ReadBase or path.len > ReadBase.len and
    path[0 ..< ReadBase.len + 1] == ReadBase & "/"

const
  ReadGroupDoc* = "{\"kind\":\"APIGroup\",\"apiVersion\":\"v1\",\"name\":\"" & ReadGroup &
    "\",\"versions\":[{\"groupVersion\":\"" & ReadGroup & "/" & ReadVersion & "\",\"version\":\"" & ReadVersion &
    "\"}],\"preferredVersion\":{\"groupVersion\":\"" & ReadGroup & "/" & ReadVersion & "\",\"version\":\"" &
    ReadVersion & "\"}}"
  ReadResourcesDoc* = "{\"kind\":\"APIResourceList\",\"apiVersion\":\"v1\",\"groupVersion\":\"" & ReadGroup & "/" &
    ReadVersion & "\",\"resources\":[" &
    "{\"name\":\"series\",\"singularName\":\"\",\"namespaced\":false,\"kind\":\"Series\",\"verbs\":[\"list\"]}," &
    "{\"name\":\"ranges\",\"singularName\":\"\",\"namespaced\":false,\"kind\":\"Range\",\"verbs\":[\"list\"]}," &
    "{\"name\":\"workloads\",\"singularName\":\"\",\"namespaced\":false,\"kind\":\"Workload\",\"verbs\":[\"list\"]}," &
    "{\"name\":\"nodes\",\"singularName\":\"\",\"namespaced\":false,\"kind\":\"NodeLanes\",\"verbs\":[\"list\"]}," &
    "{\"name\":\"events\",\"singularName\":\"\",\"namespaced\":false,\"kind\":\"Termination\",\"verbs\":[\"list\"]}]}"
