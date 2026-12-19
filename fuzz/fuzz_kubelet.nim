## libFuzzer target for the kubelet's text (src/ringstore/prom.nim): any bytes are a line of `/metrics/resource`
## and of `/metrics/cadvisor`. The parser returns and raises nothing; when it keeps a series, the kind is one the
## endpoint has. Weak form: no value is compared with a reference parser. Build and run: tools/fuzz.py.
import ringstore/prom
import harness

proc check(d: openArray[byte]) =
  let line = asString(d)
  var s: Sample
  for cadvisor in [false, true]:
    if parseLine(line, s, cadvisor):
      let ok = if cadvisor: s.kind in {kCfsPeriods .. kPsiIo} else: s.kind in {kContainerCpu .. kContainerStart}
      if not ok: fail "fuzz_kubelet", "kept a series of kind " & $s.kind & " from the wrong endpoint"

fuzzTarget("fuzz_kubelet", check)
