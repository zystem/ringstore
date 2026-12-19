# Fuzzing

Kind: explanation, with how-to steps. What the fuzz targets are, how CI runs
them, and how to run one by hand.

Two kinds of fuzzing run on this project:

- **Random inputs inside the tests** (`tests/t_fuzz.nim`, part of every
  `tools/ci.py` run): the kubelet text parser, the label selector, the request
  path and the compressed block get 20 000 random or changed inputs each, from
  a fixed seed. See [security.md](security.md).
- **Coverage-guided fuzzing with libFuzzer** (this page): the target keeps the
  inputs that reach new code, so it goes deeper than random inputs. It runs on
  GitHub with [ClusterFuzzLite](https://google.github.io/clusterfuzzlite/).

## The targets

| Target | Source | Corpus | What it checks |
|---|---|---|---|
| `fuzz_codec` | [fuzz/fuzz_codec.nim](../fuzz/fuzz_codec.nim) | `tests/corpus/codec` (298 inputs) | bytes given to `decodeBlock` return or raise only `ValueError`; bytes read as slots are encoded and decoded back to the same slots, bit for bit |
| `fuzz_kubelet` | [fuzz/fuzz_kubelet.nim](../fuzz/fuzz_kubelet.nim) | `tests/corpus/kubelet` | any bytes are a line of `/metrics/resource` and of `/metrics/cadvisor`: no exception, and a kept series has a kind of that endpoint (weak form: no value is compared with another parser) |
| `fuzz_selector` | [fuzz/fuzz_selector.nim](../fuzz/fuzz_selector.nim) | `tests/corpus/selector` | a label selector and a label list: parsing raises only `ValueError`, matching nothing, an empty selector matches all |
| `fuzz_route` | [fuzz/fuzz_route.nim](../fuzz/fuzz_route.nim) | `tests/corpus/route` | any bytes are a path of the metrics API: a route, no exception, a route with a name has a name |
| `fuzz_peer` | [fuzz/fuzz_peer.nim](../fuzz/fuzz_peer.nim) | `tests/corpus/peer` | what a peer sends in a repair answer: a compressed entry, an entry, a hex string; only `ValueError` |

A target calls the same entry point as the program. The reader of an HTTP
request is not a target: it is built on the TLS connection (`server.nim`,
`http.nim`) and needs a different harness; the table files are read from disk
and are covered by `tests/t_fuzz.nim` and `tests/t_core.nim` only.

The seeds are the strings of `tests/t_fuzz.nim` and of the tests, the blocks of the
codec corpus, and, for `fuzz_peer`, entries made by `seriesEntry`.

A crash is a fault: it is mended in the code, and its input goes into
`tests/corpus/<target>` and into a regression test in `tests/t_fuzz.nim`. No
suppression, no lower time limit and no switched-off sanitizer is used to get a
green run.

**Faults the targets found** (2026-12-16 and 2026-12-17):

- `fuzz_codec`: a block whose running sums left `int64` raised `OverflowDefect`.
- `fuzz_peer`: an empty compressed payload in a repair answer reached
  `zstdDecompress`, which read `src[0]` (`IndexDefect`, not `ValueError`), so
  a peer could stop a replica.
- `fuzz_kubelet` with the `undefined` sanitizer: Nim's `parseFloat` adds the digits of a number and of its
  exponent up in an integer, so a long one overflows. A line with more than 19 digits or an exponent of more
  than 5 digits is now refused.

**One check is off, for one library:** `libzstd.a` is compiled with
`-fno-sanitize=unsigned-integer-overflow`. zstd wraps unsigned integers on
purpose (`0 - 1` for an unknown content size), and the check stops every run
at once. Our own code keeps the check, and every other sanitizer stays on for
zstd. Whether that is acceptable is the maintainer's decision.

## In CI

| Workflow | When | What |
|---|---|---|
| [cflite_pr.yml](../.github/workflows/cflite_pr.yml) | every pull request (a required check of `main`, so no path filter: a skipped required check would block the merge) | builds the targets and fuzzes them 300 s with AddressSanitizer and again with UndefinedBehaviorSanitizer; a crash fails the run |
| [cflite_batch.yml](../.github/workflows/cflite_batch.yml) | 03:29 and 15:29 UTC every day, and by hand | the same for 3 600 s |

The targets are built in the image of
[.clusterfuzzlite/Dockerfile](../.clusterfuzzlite/Dockerfile) (the OSS-Fuzz
`base-builder` image, pinned by digest). `.clusterfuzzlite/build.sh` is one line
that calls `tools/fuzz.py build`, which builds `libzstd.a` from the pinned
source, builds each target with Nim and clang, and writes the seed corpus zip.

**No corpus is kept between runs.** ClusterFuzzLite keeps the corpus in a
separate storage repository, and none is set up, so every run starts from
`tests/corpus`. A long run therefore finds what one hour from the seeds finds.
A storage repository (and the `prune` and `coverage` modes) is a decision for
the maintainer, not done.

## By hand

Needs `clang` with the libFuzzer runtime, and Nim (`--install-nim DIR` fetches
the pinned one, checked by its SHA-256).

```bash
python3 -I tools/fuzz.py build --install-nim build/nim
python3 -I tools/fuzz.py run fuzz_codec --seconds 60
```

`build` prints the compiler lines and `fuzz: fuzz_codec: seed corpus of 298
files`. `run` prints libFuzzer's lines and its final statistics, and writes
`build/fuzz_fuzz_codec.xml` (JUnit; the exit status is the verdict).
`--seconds 0` only replays the saved inputs. A run of 20 s on 2026-12-17 on
one machine: 365 580 runs, 94 new inputs, no crash.

Long runs (more than half an hour) are not started on a developer machine:
they go to the scheduled workflow above.

## What was run

- **2026-12-17, on a developer machine:** `tools/fuzz.py build` and `run` for
  each target, 40 s each, with `UBSAN_OPTIONS=halt_on_error=1`: no crash. The
  first runs of the new targets found the two faults above.
- **2026-12-17 and 2026-12-18, in the ClusterFuzzLite image** (`docker build`
  of `.clusterfuzzlite/Dockerfile`, then `compile` as the action runs it, with
  `SANITIZER=address` and with `undefined`): all five targets built with both;
  each ran 60 s on its seed corpus with each sanitizer, exit status 0 (for
  example 2 145 636 runs of `fuzz_codec` and 4 674 569 of `fuzz_peer` with
  `address`, 3 993 981 and 7 814 565 with `undefined`). Before the fixes the
  `undefined` runs of `fuzz_kubelet` and `fuzz_peer` stopped on the faults above.
- **The first run of `cflite_pr` on GitHub (2026-12-17, run 50161840602),
  with the block codec alone:** both sanitizers, 300 s, success. The action did
  not find a corpus artifact (`cifuzz-corpus-fuzz_codec`) and started from the
  seeds.
- **Not run:** the workflows with the five targets on GitHub (they start with
  the pull request), the checks of the action itself (`bad-build-check`, the
  report of a crash).
