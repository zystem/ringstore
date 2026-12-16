## libFuzzer target for the block codec (src/ringstore/codec.nim). Build and run: tools/fuzz.py.
## Two checks on every input:
##  1. the bytes are given to decodeBlock as they are (a block read from a file or from a peer):
##     it returns, or raises only ValueError;
##  2. the bytes are read as a list of slots (a presence flag and a value each), encoded, decoded,
##     and the result must be the same slots, bit for bit.
import ringstore/codec

proc NimMain() {.importc.}

proc fail(msg: string) =
  stderr.writeLine "fuzz_codec: " & msg
  quit 1

proc check1(d: ptr UncheckedArray[byte], size: int) =
  var present: seq[bool]
  var vals: seq[float64]
  try:
    decodeBlock(toOpenArray(d, 0, size - 1), present, vals)
  except ValueError:
    discard

proc check2(d: ptr UncheckedArray[byte], size: int) =
  ## 9 bytes a slot: a flag and a float64 of the next 8 bytes.
  let n = min(size div 9, MaxSlots)
  var present = newSeq[bool](n)
  var vals: seq[float64]
  for i in 0 ..< n:
    present[i] = (d[i * 9] and 1) == 1
    if present[i]:
      var bits = 0'u64
      for j in 0 ..< 8: bits = bits or (uint64(d[i * 9 + 1 + j]) shl (8 * j))
      vals.add cast[float64](bits)
  let enc = encodeBlock(present, vals)
  var p2: seq[bool]
  var v2: seq[float64]
  try:
    decodeBlock(enc, p2, v2)
  except ValueError as e:
    fail "a block we made was refused: " & e.msg
  if p2 != present: fail "presence changed in the round trip"
  if v2.len != vals.len: fail "number of values changed"
  for i in 0 ..< vals.len:
    if cast[uint64](v2[i]) != cast[uint64](vals[i]): fail "value " & $i & " changed in the round trip"

proc LLVMFuzzerInitialize(argc: ptr cint, argv: ptr pointer): cint {.exportc.} =
  NimMain()
  0

proc LLVMFuzzerTestOneInput(data: ptr UncheckedArray[byte], size: csize_t): cint {.exportc.} =
  try:
    check1(data, int(size))
    check2(data, int(size))
  except Defect as e:
    stderr.writeLine "fuzz_codec: a Defect escaped: " & $e.name & ": " & e.msg
    quit 1
  0
