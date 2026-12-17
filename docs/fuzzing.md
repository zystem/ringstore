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

A target calls the same entry point as the program. Only the block codec is a
target so far; the other parsers (the kubelet text, the HTTP request reader,
the label selector, the table files) are not targets yet.

A crash is a fault: it is mended in the code, and its input goes into
`tests/corpus/<target>` and into a regression test in `tests/t_fuzz.nim`. No
suppression, no lower time limit and no switched-off sanitizer is used to get a
green run.

## In CI

| Workflow | When | What |
|---|---|---|
| [cflite_pr.yml](../.github/workflows/cflite_pr.yml) | a pull request that changes `src/`, `fuzz/`, `tests/corpus/`, `tools/fuzz.py` or `.clusterfuzzlite/` | builds the targets and fuzzes them 300 s with AddressSanitizer and again with UndefinedBehaviorSanitizer; a crash fails the run |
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

- **2026-12-17, on a developer machine:** `tools/fuzz.py build` and `run
  fuzz_codec --seconds 20`: built, 365 580 runs, exit status 0.
- **2026-12-17, in the ClusterFuzzLite image** (`docker build` of
  `.clusterfuzzlite/Dockerfile`, then `compile` as the action runs it, once
  with `SANITIZER=address` and once with `undefined`): both built; the output
  folder holds only the target, its seed corpus zip and `llvm-symbolizer`. Each
  target ran 10 s on the seed corpus: 497 120 runs (address) and 644 955 runs
  (undefined), exit status 0.
- **Not run:** the two workflows on GitHub (they start with the pull request),
  the checks of the action itself (`bad-build-check`, the report of a crash).
