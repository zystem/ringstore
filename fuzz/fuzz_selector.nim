## libFuzzer target for the label selector of a request (src/ringstore/selector.nim). The input is a selector, a
## newline, and a label list. Parsing returns or raises only ValueError; matching never raises; an empty
## selector matches every label list. Build and run: tools/fuzz.py.
import std/strutils
import ringstore/selector
import harness

proc check(d: openArray[byte]) =
  let text = asString(d)
  let nl = text.find('\n')
  let (sel, labels) = if nl < 0: (text, "") else: (text[0 ..< nl], text[nl + 1 .. ^1])
  try:
    let parsed = parseSelector(sel)
    discard parsed.matches(labels)
    if parsed.len == 0 and not parsed.matches(labels): fail "fuzz_selector", "an empty selector did not match"
  except ValueError:
    discard

fuzzTarget("fuzz_selector", check)
