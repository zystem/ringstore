## Randomised input for the parsers that read what other programs send: a kubelet's text (prom.nim), a label
## selector from a request (selector.nim), the path of a request (metricsapi.nim) and a compressed block of a
## file (codec.nim). Each case runs a fixed number of rounds from a fixed seed, so a failure repeats: random
## bytes, and valid input with a few bytes changed, cut or doubled. What must hold: the parser returns, or
## raises only the error it documents (ValueError); it never reads out of range or crashes. Debug builds keep
## the bounds and overflow checks on. Results: build/t_fuzz.xml (JUnit).

import std/[os, random, sequtils, streams, strutils, unittest]
import ringstore/[codec, metricsapi, prom, repair, selector, store]

let junit = newJUnitOutputFormatter(newFileStream("build/t_fuzz.xml", fmWrite))
addOutputFormatter(junit)

const Rounds = 20000
const Seed = 20261211

proc randomBytes(r: var Rand, maxLen: int, alphabet: string = ""): string =
  result = newString(r.rand(maxLen))
  for i in 0 ..< result.len:
    result[i] = if alphabet.len > 0: alphabet[r.rand(alphabet.high)] else: char(r.rand(255))

proc mutate(r: var Rand, s: string): string =
  ## A valid input with a few bytes changed, a piece cut out, or a piece doubled.
  result = s
  for _ in 0 .. r.rand(3):
    if result.len == 0: break
    let at = r.rand(result.high)
    case r.rand(3)
    of 0: result[at] = char(r.rand(255))
    of 1: result.delete(at .. min(result.high, at + r.rand(6)))
    of 2: result.insert(result[at .. min(result.high, at + r.rand(6))], at)
    else: result.insert($char(r.rand(255)), at)

const kubeletLines = [
  "container_cpu_usage_seconds_total{container=\"c\",namespace=\"ns\",pod=\"p\"} 12.5 1700000000000",
  "container_memory_working_set_bytes{container=\"c\",namespace=\"n\\\"s\",pod=\"p\"} 4096",
  "node_cpu_usage_seconds_total 1234.567 1700000000000",
  "pod_memory_working_set_bytes{namespace=\"a\",pod=\"b\"} 1e9 1700000000000",
  "# HELP node_memory_working_set_bytes help text"]

const selectors = ["app=web", "app==web,tier!=db", "app in (a,b,c),!x", "app notin (a), y", "x,!y,z=w"]

const paths = ["/apis/metrics.k8s.io/v1beta1/nodes", "/apis/metrics.k8s.io/v1beta1/namespaces/ns/pods/p",
               "/apis/metrics.k8s.io/v1beta1/pods", "/apis/metrics.k8s.io", "/apis/metrics.k8s.io/v1beta1/"]

suite "fuzz":
  test "the kubelet's text: random bytes and changed lines":
    var r = initRand(Seed)
    var s: Sample
    for i in 0 ..< Rounds:
      let line = if i mod 2 == 0: randomBytes(r, 200, "abcdefgh_{}=\",\\ 0123456789.e+-#\n")
                 else: mutate(r, kubeletLines[r.rand(kubeletLines.high)])
      discard parseLine(line, s)
    check true

  test "a label selector: random text and changed selectors raise only ValueError":
    var r = initRand(Seed + 1)
    for i in 0 ..< Rounds:
      let text = if i mod 2 == 0: randomBytes(r, 80, "abc=!,() \tinot")
                 else: mutate(r, selectors[r.rand(selectors.high)])
      try:
        let sel = parseSelector(text)
        discard sel.matches("app=web\ntier=db\n")
        discard sel.matches("")
      except ValueError:
        discard
    check true

  test "the path of a request: any text is a route, nothing raises":
    var r = initRand(Seed + 2)
    for i in 0 ..< Rounds:
      let path = if i mod 2 == 0: "/apis/" & randomBytes(r, 60, "metrics.k8sio/v1beta12nodpyc-")
                 else: mutate(r, paths[r.rand(paths.high)])
      discard parseRoute(path)
    check true

  test "a compressed block: changed and cut blocks raise only ValueError":
    var r = initRand(Seed + 3)
    var vals: seq[float64]
    for i in 0 ..< 60: vals.add float64(i * 3) + 0.25
    let good = encodeBlock(newSeqWith(60, true), vals)
    var p: seq[bool]
    var v: seq[float64]
    for i in 0 ..< Rounds div 4:
      var data = good
      case r.rand(2)
      of 0: data.setLen r.rand(data.len)
      of 1:
        for _ in 0 .. r.rand(3): data[r.rand(data.high)] = byte(r.rand(255))
      else:
        data = @[]
        for _ in 0 ..< r.rand(80): data.add byte(r.rand(255))
      try:
        decodeBlock(data, p, v)
      except ValueError:
        discard
    check true

  test "the codec: a block whose sums leave int64 is refused, and the saved corpus replays (fuzz/fuzz_codec.nim)":
    # Found by libFuzzer on 2026-12-16: undiffs raised OverflowDefect, which no `except ValueError` catches.
    let overflow = @[0xff'u8, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0x1f, 0x05, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02,
                     0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02]
    var p: seq[bool]
    var v: seq[float64]
    try:
      decodeBlock(overflow, p, v)
    except ValueError:
      discard
    var files = 0
    for f in walkFiles("tests/corpus/codec/*"):
      let data = cast[seq[byte]](readFile(f))
      try:
        decodeBlock(data, p, v)
      except ValueError:
        discard
      inc files
    check files > 100

  test "found by libFuzzer on 2026-12-17: an empty compressed entry and a very long exponent are refused, not crashes":
    # fuzz_peer: a peer's empty payload reached zstdDecompress, which read src[0] (IndexDefect, not ValueError).
    var blocks: Blocks
    expect ValueError:
      TableFile(sealed: true, path: "peer", fd: -1).decodeEntry(@[], blocks)
    # fuzz_kubelet (UndefinedBehaviorSanitizer): parseFloat added the digits of an exponent up in an int.
    var s: Sample
    check not parseLine("container_cpu_usage_seconds_total 1e99999999999999999999 1700000000000", s)
    check not parseLine("container_cpu_usage_seconds_total 1e-9223372036854775800 1", s)
    # fuzz_kubelet with the `undefined` sanitizer: the same for the digits of the number
    check not parseLine("container_cpu_usage_seconds_total 12345678901234567890123 1", s)
    check not parseLine("container_cpu_usage_seconds_total 0.00000000000000000000012 1", s)
    check parseLine("container_cpu_usage_seconds_total 1234567890123456789 1", s)
    check parseLine("container_cpu_usage_seconds_total 1.5e3 1", s)

  test "the saved corpora of the other fuzz targets replay (fuzz/fuzz_*.nim)":
    var files = 0
    var s: Sample
    for f in walkFiles("tests/corpus/kubelet/*"):
      let line = readFile(f)
      discard parseLine(line, s, false)
      discard parseLine(line, s, true)
      inc files
    for f in walkFiles("tests/corpus/selector/*"):
      let text = readFile(f)
      let nl = text.find('\n')
      try:
        discard parseSelector(if nl < 0: text else: text[0 ..< nl]).matches(if nl < 0: "" else: text[nl + 1 .. ^1])
      except ValueError:
        discard
      inc files
    for f in walkFiles("tests/corpus/route/*"):
      discard parseRoute(readFile(f))
      inc files
    for f in walkFiles("tests/corpus/peer/*"):
      let data = cast[seq[byte]](readFile(f))
      if data.len == 0: continue
      var blocks: Blocks
      try:
        if data[0] mod 3 == 2: discard hexBytes(readFile(f)[1 .. ^1])
        else: TableFile(sealed: data[0] mod 3 == 0, path: "peer", fd: -1).decodeEntry(data[1 .. ^1], blocks)
      except ValueError:
        discard
      inc files
    check files > 80

junit.close()
quit(if programResult == 0: 0 else: 1)
