## libFuzzer target for what a peer sends in a repair answer (src/ringstore/store.nim, repair.nim). The first
## byte picks the reader, the rest is the input:
##  0  a compressed entry of a sealed file (zstd, then the blocks);
##  1  an entry as it is inside (a count, then length-prefixed blocks);
##  2  a hex string of a line of the answer.
## Each returns, or raises only ValueError. Build and run: tools/fuzz.py.
import ringstore/[repair, store]
import harness

proc check(d: openArray[byte]) =
  if d.len == 0: return
  let rest = @(d.toOpenArray(1, d.high))
  try:
    case d[0] mod 3
    of 0, 1:
      var blocks: Blocks
      TableFile(sealed: d[0] mod 3 == 0, path: "peer", fd: -1).decodeEntry(rest, blocks)
    else:
      let b = hexBytes(asString(rest))
      if b.len != rest.len div 2: fail "fuzz_peer", "hexBytes returned the wrong length"
  except ValueError:
    discard

fuzzTarget("fuzz_peer", check)
