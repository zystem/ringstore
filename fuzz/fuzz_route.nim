## libFuzzer target for the path of a request to the metrics API (src/ringstore/metricsapi.nim): any bytes are a
## path, and the parser returns a route and raises nothing. The routes that carry a name carry a non-empty one.
## Build and run: tools/fuzz.py.
import ringstore/metricsapi
import harness

proc check(d: openArray[byte]) =
  let p = parseRoute(asString(d))
  case p.route
  of rNode: (if p.name.len == 0: fail "fuzz_route", "a node route without a name")
  of rNsPods: (if p.ns.len == 0: fail "fuzz_route", "a namespace route without a namespace")
  of rPod: (if p.ns.len == 0 or p.name.len == 0: fail "fuzz_route", "a pod route without a namespace or a name")
  else: discard

fuzzTarget("fuzz_route", check)
