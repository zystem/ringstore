## What every libFuzzer target of fuzz/ shares: the two entry points libFuzzer calls, and `fail`.
## A target is `fuzzTarget("name", check)` with `check(input: openArray[byte])`. A Defect (an overflow, an
## index out of range) that escapes `check` is a crash; `check` itself may raise nothing but what it catches.
## Build and run: tools/fuzz.py.

proc NimMain() {.importc.}

proc fail*(target, msg: string) =
  stderr.writeLine target & ": " & msg
  quit 1

template fuzzTarget*(target: static string, check: untyped) =
  proc LLVMFuzzerInitialize(argc: ptr cint, argv: ptr pointer): cint {.exportc.} =
    NimMain()
    0

  proc LLVMFuzzerTestOneInput(data: ptr UncheckedArray[byte], size: csize_t): cint {.exportc.} =
    try:
      check(toOpenArray(data, 0, int(size) - 1))
    except Defect as e:
      stderr.writeLine target & ": a Defect escaped: " & $e.name & ": " & e.msg
      quit 1
    0

proc asString*(d: openArray[byte]): string =
  result = newString(d.len)
  for i, b in d: result[i] = char(b)
