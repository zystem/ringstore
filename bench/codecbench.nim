## codecbench: compares block codecs for ringstore on real series.
##
## Input: a VictoriaMetrics `/api/v1/export` dump (JSON lines), zstd-compressed.
## Each series is put on a grid of fixed slots (step in seconds); a slot keeps
## the last sample that falls into it. Slots are cut into blocks of up to
## `BlockSlots`. Every codec encodes every block, decodes it again, and the
## result must equal the input bit for bit (presence and float64 bits).
##
## Output: a table on stdout and a JUnit XML file (one testcase per codec and
## step) with the numbers as properties. A codec whose round trip differs is a
## failure.
##
## Usage: codecbench <export.jsonl.zst> <result.xml> [step seconds ...]

import std/[json, math, monotimes, os, osproc, sequtils, streams, strformat,
            strutils, tables, times, xmltree, bitops, algorithm]

# ---------------------------------------------------------------- zstd (dynlib)

const zstdLib = "libzstd.so.1"
proc ZSTD_isError(code: csize_t): cuint {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_createCCtx(): pointer {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_createDCtx(): pointer {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_compressCCtx(c: pointer, dst: pointer, cap: csize_t, src: pointer,
                       n: csize_t, level: cint): csize_t {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_decompressDCtx(d: pointer, dst: pointer, cap: csize_t, src: pointer,
                         n: csize_t): csize_t {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_sizeof_CCtx(c: pointer): csize_t {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_sizeof_DCtx(d: pointer): csize_t {.importc, dynlib: zstdLib, cdecl.}
proc ZSTD_versionString(): cstring {.importc, dynlib: zstdLib, cdecl.}

const BlockSlots = 1024
const MaxBlockBytes = 2 + 1 + BlockSlots div 8 + 2 + BlockSlots * 10 + 64

type Zstd = object
  c, d: pointer
  level: int

proc newZstd(level: int): Zstd =
  result = Zstd(c: ZSTD_createCCtx(), d: ZSTD_createDCtx(), level: level)
  doAssert result.c != nil and result.d != nil

proc compress(z: Zstd, src: seq[byte]): seq[byte] =
  result = newSeq[byte](MaxBlockBytes * 2)
  let n = ZSTD_compressCCtx(z.c, result[0].addr, csize_t(result.len),
                            src[0].unsafeAddr, csize_t(src.len), cint(z.level))
  doAssert ZSTD_isError(n) == 0, "zstd compress failed"
  result.setLen(int(n))

proc decompress(z: Zstd, src: openArray[byte]): seq[byte] =
  result = newSeq[byte](MaxBlockBytes * 2)
  let n = ZSTD_decompressDCtx(z.d, result[0].addr, csize_t(result.len),
                              src[0].unsafeAddr, csize_t(src.len))
  doAssert ZSTD_isError(n) == 0, "zstd decompress failed"
  result.setLen(int(n))

# ---------------------------------------------------------------- bit I/O

type BitWriter = object
  buf: seq[byte]
  used: int          # bits used in the last byte (0 = start a new byte)

proc put(w: var BitWriter, v: uint64, n: int) =
  var rem = n
  while rem > 0:
    if w.used == 0: w.buf.add 0
    let free = 8 - w.used
    let take = min(free, rem)
    let bits = (v shr (rem - take)) and ((1'u64 shl take) - 1)
    w.buf[^1] = w.buf[^1] or byte(bits shl (free - take))
    w.used = (w.used + take) and 7
    rem -= take

type BitReader = object
  pos: int           # bit position from `start`
  start: int

proc get(r: var BitReader, data: openArray[byte], n: int): uint64 =
  var rem = n
  while rem > 0:
    let idx = r.start + (r.pos shr 3)
    let off = r.pos and 7
    let avail = 8 - off
    let take = min(avail, rem)
    let bits = (uint64(data[idx]) shr (avail - take)) and ((1'u64 shl take) - 1)
    result = (result shl take) or bits
    r.pos += take
    rem -= take

# ---------------------------------------------------------------- varint, zigzag

proc zz(x: int64): uint64 {.inline.} = cast[uint64]((x shl 1) xor (x shr 63))
proc unzz(u: uint64): int64 {.inline.} = cast[int64](u shr 1) xor -cast[int64](u and 1)

proc putVar(buf: var seq[byte], u: uint64) =
  var v = u
  while v >= 0x80'u64:
    buf.add byte((v and 0x7f) or 0x80)
    v = v shr 7
  buf.add byte(v)

proc varLen(u: uint64): int {.inline.} =
  result = 1
  var v = u shr 7
  while v != 0:
    inc result
    v = v shr 7

proc getVar(data: openArray[byte], pos: var int): uint64 =
  var shift = 0
  while true:
    let b = data[pos]
    inc pos
    result = result or (uint64(b and 0x7f) shl shift)
    if (b and 0x80) == 0: break
    shift += 7

# ---------------------------------------------------------------- block layout
# Every block starts with: u16 slot count, presence (0 = all present,
# 1 + ceil(n/8) bytes of bits otherwise). Codecs differ in what follows.

type Block = object
  present: seq[bool]
  vals: seq[float64]   # only present slots, in slot order

proc putHeader(buf: var seq[byte], b: Block) =
  let n = b.present.len
  buf.add byte(n and 0xff)
  buf.add byte(n shr 8)
  if b.present.allIt(it):
    buf.add 0
  else:
    buf.add 1
    var cur = 0'u8
    for i, p in b.present:
      if p: cur = cur or (1'u8 shl (i and 7))
      if (i and 7) == 7 or i == n - 1:
        buf.add cur
        cur = 0

proc getHeader(data: openArray[byte], pos: var int): seq[bool] =
  let n = int(data[0]) or (int(data[1]) shl 8)
  pos = 2
  result = newSeq[bool](n)
  if data[pos] == 0:
    inc pos
    for i in 0 ..< n: result[i] = true
  else:
    inc pos
    for i in 0 ..< n:
      result[i] = ((data[pos + (i shr 3)] shr (i and 7)) and 1) == 1
    pos += (n + 7) div 8

# ---------------------------------------------------------------- Gorilla XOR

proc gorillaEnc(vals: openArray[float64], buf: var seq[byte]) =
  var w = BitWriter()
  if vals.len > 0:
    var prev = cast[uint64](vals[0])
    w.put(prev, 64)
    var pl = 65
    var pt = 0
    for i in 1 ..< vals.len:
      let cur = cast[uint64](vals[i])
      let x = cur xor prev
      if x == 0:
        w.put(0, 1)
      else:
        var lz = countLeadingZeroBits(x)
        let tz = countTrailingZeroBits(x)
        if lz > 31: lz = 31
        if pl <= 64 and lz >= pl and tz >= pt:
          w.put(0b10, 2)
          w.put(x shr pt, 64 - pl - pt)
        else:
          let m = 64 - lz - tz
          w.put(0b11, 2)
          w.put(uint64(lz), 5)
          w.put(uint64(m and 63), 6)
          w.put(x shr tz, m)
          pl = lz
          pt = tz
      prev = cur
  buf.add w.buf

proc gorillaDec(data: openArray[byte], start, count: int): seq[float64] =
  result = newSeq[float64](count)
  if count == 0: return
  var r = BitReader(start: start)
  var prev = r.get(data, 64)
  result[0] = cast[float64](prev)
  var pl = 0
  var pt = 0
  for i in 1 ..< count:
    if r.get(data, 1) == 0:
      discard
    elif r.get(data, 1) == 0:
      let m = 64 - pl - pt
      prev = prev xor (r.get(data, m) shl pt)
    else:
      pl = int(r.get(data, 5))
      var m = int(r.get(data, 6))
      if m == 0: m = 64
      pt = 64 - pl - m
      prev = prev xor (r.get(data, m) shl pt)
    result[i] = cast[float64](prev)

# ---------------------------------------------------------------- decimal scale

const pow10 = [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12]

proc findScale(vals: openArray[float64]): int =
  ## Smallest e such that every value is exactly q / 10^e with an integer q
  ## below 2^53; -1 when there is none (NaN, -0.0, too many digits).
  for v in vals:
    if v != v or (v == 0.0 and signbit(v)): return -1
  for e in 0 .. pow10.high:
    var ok = true
    for v in vals:
      let s = v * pow10[e]
      if abs(s) >= 9.0e15:
        ok = false
        break
      if round(s) / pow10[e] != v:
        ok = false
        break
    if ok: return e
  -1

proc diffs(q: var seq[int64], k: int) =
  for t in 1 .. k:
    for i in countdown(q.high, t):
      q[i] = q[i] - q[i - 1]

proc undiffs(q: var seq[int64], k: int) =
  for t in countdown(k, 1):
    for i in t .. q.high:
      q[i] = q[i] + q[i - 1]

proc quantize(vals: openArray[float64], e: int): seq[int64] =
  result = newSeq[int64](vals.len)
  for i, v in vals: result[i] = int64(round(v * pow10[e]))

proc bestOrder(q: seq[int64]): (int, seq[int64]) =
  var best = -1
  var bestLen = high(int)
  var bestD: seq[int64]
  for k in 0 .. 2:
    var d = q
    diffs(d, k)
    var n = 0
    for x in d: n += varLen(zz(x))
    if n < bestLen:
      bestLen = n
      best = k
      bestD = d
  (best, bestD)

# ---------------------------------------------------------------- codecs

type Codec = enum
  cGorilla = "gorilla"
  cGorillaZstd = "gorilla+zstd3"
  cRawZstd3 = "float64+zstd3"
  cIntVarint = "int-delta-varint"
  cIntVarintZstd3 = "int-delta-varint+zstd3"
  cIntVarintZstd9 = "int-delta-varint+zstd9"
  cIntVarintZstd19 = "int-delta-varint+zstd19"
  cIntShuffleZstd3 = "int-delta-shuffle+zstd3"

const ModeFallback = 0xff'u8

proc encInner(c: Codec, b: Block, fallbacks: var int): seq[byte] =
  putHeader(result, b)
  case c
  of cGorilla, cGorillaZstd:
    gorillaEnc(b.vals, result)
  of cRawZstd3:
    for v in b.vals:
      let u = cast[uint64](v)
      for s in 0 .. 7: result.add byte((u shr (8 * s)) and 0xff)
  of cIntVarint, cIntVarintZstd3, cIntVarintZstd9, cIntVarintZstd19, cIntShuffleZstd3:
    let e = findScale(b.vals)
    if e < 0:
      inc fallbacks
      result.add ModeFallback
      gorillaEnc(b.vals, result)
    else:
      let (k, d) = bestOrder(quantize(b.vals, e))
      result.add byte(e)
      result.add byte(k)
      if c == cIntShuffleZstd3:
        for s in 0 .. 7:
          for x in d: result.add byte((zz(x) shr (8 * s)) and 0xff)
      else:
        for x in d: result.putVar zz(x)

proc decInner(c: Codec, data: openArray[byte]): Block =
  var pos = 0
  result.present = getHeader(data, pos)
  let count = result.present.countIt(it)
  case c
  of cGorilla, cGorillaZstd:
    result.vals = gorillaDec(data, pos, count)
  of cRawZstd3:
    result.vals = newSeq[float64](count)
    for i in 0 ..< count:
      var u = 0'u64
      for s in 0 .. 7: u = u or (uint64(data[pos + 8 * i + s]) shl (8 * s))
      result.vals[i] = cast[float64](u)
  of cIntVarint, cIntVarintZstd3, cIntVarintZstd9, cIntVarintZstd19, cIntShuffleZstd3:
    let mode = data[pos]
    inc pos
    if mode == ModeFallback:
      result.vals = gorillaDec(data, pos, count)
    else:
      let e = int(mode)
      let k = int(data[pos])
      inc pos
      var q = newSeq[int64](count)
      if c == cIntShuffleZstd3:
        for i in 0 ..< count:
          var u = 0'u64
          for s in 0 .. 7: u = u or (uint64(data[pos + s * count + i]) shl (8 * s))
          q[i] = unzz(u)
      else:
        for i in 0 ..< count: q[i] = unzz(getVar(data, pos))
      undiffs(q, k)
      result.vals = newSeq[float64](count)
      for i in 0 ..< count: result.vals[i] = float64(q[i]) / pow10[e]

proc zstdLevel(c: Codec): int =
  case c
  of cGorillaZstd, cRawZstd3, cIntVarintZstd3, cIntShuffleZstd3: 3
  of cIntVarintZstd9: 9
  of cIntVarintZstd19: 19
  else: 0

# ---------------------------------------------------------------- input

type Series = object
  metric: string
  present: seq[bool]
  vals: seq[float64]   # per slot; meaningful only where present

proc loadExport(path: string): seq[tuple[metric: string, ts: seq[int64], vals: seq[float64]]] =
  let p = startProcess("zstd", args = ["-dc", "--", path], options = {poUsePath})
  let s = p.outputStream
  var line = ""
  while s.readLine(line):
    if line.len == 0: continue
    let j = parseJson(line)
    var ts: seq[int64]
    var vs: seq[float64]
    let jt = j["timestamps"]
    let jv = j["values"]
    for i in 0 ..< jt.len:
      let v = jv[i]
      if v.kind notin {JInt, JFloat}: continue
      ts.add jt[i].getBiggestInt
      vs.add(if v.kind == JInt: float64(v.getBiggestInt) else: v.getFloat)
    result.add (j["metric"]["__name__"].getStr, ts, vs)
  doAssert p.waitForExit() == 0, "zstd -dc failed"
  p.close()

proc toGrid(raw: seq[tuple[metric: string, ts: seq[int64], vals: seq[float64]]],
            step: int): seq[Series] =
  var t0 = high(int64)
  var t1 = low(int64)
  for r in raw:
    for t in r.ts:
      t0 = min(t0, t div 1000)
      t1 = max(t1, t div 1000)
  let start = (t0 div step) * step
  let slots = int((t1 - start) div step) + 1
  for r in raw:
    var s = Series(metric: r.metric, present: newSeq[bool](slots),
                   vals: newSeq[float64](slots))
    for i, t in r.ts:
      let slot = int((t div 1000 - start) div step)
      s.present[slot] = true
      s.vals[slot] = r.vals[i]
    result.add s

proc blocks(s: Series): seq[Block] =
  var i = 0
  while i < s.present.len:
    let j = min(i + BlockSlots, s.present.len)
    var b = Block(present: s.present[i ..< j])
    if b.present.anyIt(it):
      for k in i ..< j:
        if s.present[k]: b.vals.add s.vals[k]
      result.add b
    i = j

# ---------------------------------------------------------------- run

type Result = object
  codec: Codec
  step: int
  points: int
  bytes: int
  bytesByMetric: Table[string, int]
  pointsByMetric: Table[string, int]
  encNs, decNs: int64
  fallbacks, blocks: int
  mismatches: int
  cctxBytes, dctxBytes: int

proc sameBits(a, b: Block): bool =
  if a.present != b.present or a.vals.len != b.vals.len: return false
  for i in 0 ..< a.vals.len:
    if cast[uint64](a.vals[i]) != cast[uint64](b.vals[i]): return false
  true

proc run(c: Codec, step: int, grid: seq[Series]): Result =
  result = Result(codec: c, step: step)
  let lvl = zstdLevel(c)
  let z = if lvl > 0: newZstd(lvl) else: Zstd()
  var encoded: seq[(string, Block, seq[byte])]
  let t0 = getMonoTime()
  for s in grid:
    for b in blocks(s):
      var bytes = encInner(c, b, result.fallbacks)
      if lvl > 0: bytes = z.compress(bytes)
      encoded.add (s.metric, b, bytes)
  result.encNs = (getMonoTime() - t0).inNanoseconds
  var decoded = newSeq[Block](encoded.len)
  let t1 = getMonoTime()
  for i, e in encoded:
    let inner = if lvl > 0: z.decompress(e[2]) else: e[2]
    decoded[i] = decInner(c, inner)
  result.decNs = (getMonoTime() - t1).inNanoseconds
  for i, e in encoded:
    inc result.blocks
    result.points += e[1].vals.len
    result.bytes += e[2].len
    result.bytesByMetric.mgetOrPut(e[0], 0) += e[2].len
    result.pointsByMetric.mgetOrPut(e[0], 0) += e[1].vals.len
    if not sameBits(e[1], decoded[i]): inc result.mismatches
  if lvl > 0:
    result.cctxBytes = int(ZSTD_sizeof_CCtx(z.c))
    result.dctxBytes = int(ZSTD_sizeof_DCtx(z.d))

proc bpp(bytes, points: int): float = (if points == 0: 0.0 else: bytes / points)

proc prop(name, value: string): XmlNode =
  result = newElement("property")
  result.attrs = {"name": name, "value": value}.toXmlAttributes

proc main() =
  let args = commandLineParams()
  if args.len < 2:
    quit "usage: codecbench <export.jsonl.zst> <result.xml> [step seconds ...]"
  let steps = if args.len > 2: args[2 .. ^1].mapIt(parseInt(it)) else: @[10, 30]
  let raw = loadExport(args[0])
  echo &"zstd {ZSTD_versionString()}, series {raw.len}, block {BlockSlots} slots"
  var results: seq[Result]
  for step in steps:
    let grid = toGrid(raw, step)
    for c in Codec:
      results.add run(c, step, grid)
  let metrics = toSeq(results[0].bytesByMetric.keys).sorted
  echo ""
  var hdr = &"""{"codec":<26}{"step":>5}{"points":>10}{"B/pt":>7}{"ratio":>7}"""
  for m in metrics: hdr.add &"""{m.split('_')[1] & " B/pt":>12}"""
  hdr.add &"""{"enc ns/pt":>11}{"dec ns/pt":>11}{"fallback":>10}{"ctx KiB":>9}{"ok":>5}"""
  echo hdr
  var suites = newElement("testsuites")
  var suite = newElement("testsuite")
  var failures = 0
  for r in results:
    let b = bpp(r.bytes, r.points)
    var line = &"{$r.codec:<26}{r.step:>5}{r.points:>10}{b:>7.3f}{16.0 / b:>7.1f}"
    for m in metrics:
      line.add &"{bpp(r.bytesByMetric.getOrDefault(m), r.pointsByMetric.getOrDefault(m)):>12.3f}"
    let encPt = r.encNs.float / r.points.float
    let decPt = r.decNs.float / r.points.float
    let ctx = (r.cctxBytes + r.dctxBytes) div 1024
    line.add &"{encPt:>11.1f}{decPt:>11.1f}{r.fallbacks:>5}/{r.blocks:<4}{ctx:>9}{(if r.mismatches == 0: \"yes\" else: \"NO\"):>5}"
    echo line
    var tc = newElement("testcase")
    tc.attrs = {"classname": "codecbench.step" & $r.step, "name": $r.codec,
                "time": formatFloat((r.encNs + r.decNs).float / 1e9, ffDecimal, 3)}.toXmlAttributes
    var props = newElement("properties")
    props.add prop("step_seconds", $r.step)
    props.add prop("points", $r.points)
    props.add prop("bytes", $r.bytes)
    props.add prop("bytes_per_point", formatFloat(b, ffDecimal, 4))
    for m in metrics:
      props.add prop("bytes_per_point." & m,
        formatFloat(bpp(r.bytesByMetric.getOrDefault(m), r.pointsByMetric.getOrDefault(m)), ffDecimal, 4))
    props.add prop("encode_ns_per_point", formatFloat(encPt, ffDecimal, 1))
    props.add prop("decode_ns_per_point", formatFloat(decPt, ffDecimal, 1))
    props.add prop("blocks", $r.blocks)
    props.add prop("fallback_blocks", $r.fallbacks)
    props.add prop("zstd_cctx_bytes", $r.cctxBytes)
    props.add prop("zstd_dctx_bytes", $r.dctxBytes)
    tc.add props
    if r.mismatches > 0:
      inc failures
      var f = newElement("failure")
      f.attrs = {"message": &"{r.mismatches} blocks differ after decode"}.toXmlAttributes
      tc.add f
    suite.add tc
  suite.attrs = {"name": "codecbench", "tests": $results.len,
                 "failures": $failures, "errors": "0"}.toXmlAttributes
  suites.add suite
  writeFile(args[1], xmlHeader & $suites & "\n")
  if failures > 0: quit(1)

main()
