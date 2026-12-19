## Block codec: slots of a fixed step, a presence bitmap and values that are
## turned into integers by a decimal scale, differenced (order 0-2), zigzagged,
## written as varints and compressed with zstd. A block whose values have no
## exact decimal scale falls back to Gorilla XOR. Lossless bit for bit.
##
## Inner block: u16 slot count, presence (0 = all, or 1 + bits), mode byte
## (decimal exponent, or 0xff for the fallback), order byte, payload.

import std/[bitops, math]

const MaxSlots* = 1024

# ---------------------------------------------------------------- zstd

when defined(zstdStatic):
  ## linked in from libzstd.a (tools/static.py), no shared library needed
  proc ZSTD_isError(code: csize_t): cuint {.importc, cdecl.}
  proc ZSTD_createCCtx(): pointer {.importc, cdecl.}
  proc ZSTD_createDCtx(): pointer {.importc, cdecl.}
  proc ZSTD_compressCCtx(c: pointer, dst: pointer, cap: csize_t, src: pointer,
                         n: csize_t, level: cint): csize_t {.importc, cdecl.}
  proc ZSTD_decompressDCtx(d: pointer, dst: pointer, cap: csize_t, src: pointer,
                           n: csize_t): csize_t {.importc, cdecl.}
  proc ZSTD_compressBound(n: csize_t): csize_t {.importc, cdecl.}
  proc ZSTD_sizeof_CCtx*(c: pointer): csize_t {.importc, cdecl.}
  proc ZSTD_sizeof_DCtx*(d: pointer): csize_t {.importc, cdecl.}

else:
  const zstdLib = "libzstd.so.1"
  proc ZSTD_isError(code: csize_t): cuint {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_createCCtx(): pointer {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_createDCtx(): pointer {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_compressCCtx(c: pointer, dst: pointer, cap: csize_t, src: pointer,
                         n: csize_t, level: cint): csize_t {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_decompressDCtx(d: pointer, dst: pointer, cap: csize_t, src: pointer,
                           n: csize_t): csize_t {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_compressBound(n: csize_t): csize_t {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_sizeof_CCtx*(c: pointer): csize_t {.importc, dynlib: zstdLib, cdecl.}
  proc ZSTD_sizeof_DCtx*(d: pointer): csize_t {.importc, dynlib: zstdLib, cdecl.}

var cctx {.threadvar.}: pointer   # one pair of zstd contexts per thread
var dctx {.threadvar.}: pointer

proc zstdCompress*(src: openArray[byte], level = 3): seq[byte] =
  if cctx == nil: cctx = ZSTD_createCCtx()
  result = newSeq[byte](int(ZSTD_compressBound(csize_t(src.len))))
  let n = ZSTD_compressCCtx(cctx, result[0].addr, csize_t(result.len),
                            src[0].unsafeAddr, csize_t(src.len), cint(level))
  doAssert ZSTD_isError(n) == 0, "zstd compress failed"
  result.setLen(int(n))

proc zstdDecompress*(src: openArray[byte], maxLen: int): seq[byte] =
  if src.len == 0: raise newException(ValueError, "zstd: empty block")   # a peer can send one; src[0] would be out of range
  if dctx == nil: dctx = ZSTD_createDCtx()
  result = newSeq[byte](maxLen)
  let n = ZSTD_decompressDCtx(dctx, result[0].addr, csize_t(result.len),
                              src[0].unsafeAddr, csize_t(src.len))
  if ZSTD_isError(n) != 0: raise newException(ValueError, "zstd: corrupt block")
  result.setLen(int(n))

proc zstdContextBytes*(): int =
  (if cctx != nil: int(ZSTD_sizeof_CCtx(cctx)) else: 0) +
    (if dctx != nil: int(ZSTD_sizeof_DCtx(dctx)) else: 0)

# ---------------------------------------------------------------- primitives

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
    if pos >= data.len or shift > 63: raise newException(ValueError, "bad varint")
    let b = data[pos]
    inc pos
    result = result or (uint64(b and 0x7f) shl shift)
    if (b and 0x80) == 0: break
    shift += 7

type BitWriter = object
  buf: seq[byte]
  used: int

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

proc getBits(data: openArray[byte], start: int, pos: var int, n: int): uint64 =
  var rem = n
  while rem > 0:
    let idx = start + (pos shr 3)
    if idx >= data.len: raise newException(ValueError, "bit stream too short")
    let off = pos and 7
    let avail = 8 - off
    let take = min(avail, rem)
    let bits = (uint64(data[idx]) shr (avail - take)) and ((1'u64 shl take) - 1)
    result = (result shl take) or bits
    pos += take
    rem -= take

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
  var pos = 0
  var prev = getBits(data, start, pos, 64)
  result[0] = cast[float64](prev)
  var pl, pt: int
  for i in 1 ..< count:
    if getBits(data, start, pos, 1) == 0:
      discard
    elif getBits(data, start, pos, 1) == 0:
      prev = prev xor (getBits(data, start, pos, 64 - pl - pt) shl pt)
    else:
      pl = int(getBits(data, start, pos, 5))
      var m = int(getBits(data, start, pos, 6))
      if m == 0: m = 64
      pt = 64 - pl - m
      prev = prev xor (getBits(data, start, pos, m) shl pt)
    result[i] = cast[float64](prev)

const pow10 = [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12]
const ModeFallback = 0xff'u8

proc findScale(vals: openArray[float64]): int =
  for v in vals:
    if v != v or (v == 0.0 and signbit(v)): return -1
  for e in 0 .. pow10.high:
    var ok = true
    for v in vals:
      let s = v * pow10[e]
      if abs(s) >= 9.0e15 or round(s) / pow10[e] != v:
        ok = false
        break
    if ok: return e
  -1

proc diffs(q: var seq[int64], k: int) =
  for t in 1 .. k:
    for i in countdown(q.high, t): q[i] = q[i] - q[i - 1]

proc undiffs(q: var seq[int64], k: int) =
  for t in countdown(k, 1):
    for i in t .. q.high:
      let a = q[i]
      let b = q[i - 1]
      # a corrupt block can make the sum leave int64: a bad block, not an OverflowDefect
      if (b > 0 and a > high(int64) - b) or (b < 0 and a < low(int64) - b):
        raise newException(ValueError, "block values out of range")
      q[i] = a + b

# ---------------------------------------------------------------- block

proc encodeBlock*(present: openArray[bool], vals: openArray[float64]): seq[byte] =
  ## `vals` holds the values of the present slots only, in slot order.
  let n = present.len
  doAssert n <= MaxSlots
  result.add byte(n and 0xff)
  result.add byte(n shr 8)
  var all = true
  for p in present:
    if not p:
      all = false
      break
  if all:
    result.add 0
  else:
    result.add 1
    var cur = 0'u8
    for i, p in present:
      if p: cur = cur or (1'u8 shl (i and 7))
      if (i and 7) == 7 or i == n - 1:
        result.add cur
        cur = 0
  let e = findScale(vals)
  if e < 0:
    result.add ModeFallback
    result.add 0
    gorillaEnc(vals, result)
    return
  var q = newSeq[int64](vals.len)
  for i, v in vals: q[i] = int64(round(v * pow10[e]))
  var bestK = 0
  var bestLen = high(int)
  for k in 0 .. 2:
    var d = q
    diffs(d, k)
    var l = 0
    for x in d: l += varLen(zz(x))
    if l < bestLen:
      bestLen = l
      bestK = k
  diffs(q, bestK)
  result.add byte(e)
  result.add byte(bestK)
  for x in q: result.putVar zz(x)

proc decodeBlock*(data: openArray[byte], present: var seq[bool], vals: var seq[float64]) =
  if data.len < 3: raise newException(ValueError, "block too short")
  let n = int(data[0]) or (int(data[1]) shl 8)
  if n > MaxSlots: raise newException(ValueError, "block too long")
  present.setLen n
  var pos = 3
  if data[2] == 0:
    for i in 0 ..< n: present[i] = true
  else:
    if pos + (n + 7) div 8 > data.len: raise newException(ValueError, "bitmap short")
    for i in 0 ..< n: present[i] = ((data[pos + (i shr 3)] shr (i and 7)) and 1) == 1
    pos += (n + 7) div 8
  var count = 0
  for p in present:
    if p: inc count
  if pos + 2 > data.len: raise newException(ValueError, "mode missing")
  let mode = data[pos]
  let k = int(data[pos + 1])
  pos += 2
  if mode == ModeFallback:
    vals = gorillaDec(data, pos, count)
    return
  let e = int(mode)
  if e > pow10.high or k > 2: raise newException(ValueError, "bad mode")
  var q = newSeq[int64](count)
  for i in 0 ..< count: q[i] = unzz(getVar(data, pos))
  undiffs(q, k)
  vals.setLen count
  for i in 0 ..< count: vals[i] = float64(q[i]) / pow10[e]

proc maxInnerBytes*(): int = 2 + 1 + MaxSlots div 8 + 2 + MaxSlots * 10 + 1024
