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
| [fuzz_pr.yml](../.github/workflows/fuzz_pr.yml) | every pull request (a required check of `main`, `fuzz / tools/fuzz.py`, so no path filter: a skipped required check would block the merge) | the shared workflow `fuzz-pr-libfuzzer.yml` of [zystem/ci](https://github.com/zystem/ci) (pinned by hash) runs `tools/fuzz.py` for 300 s on the runner, with address and undefined behaviour sanitizers together, from `tests/corpus`; the JUnit file is read, a crash or a target under 90 % of its time fails the run; the pinned Nim and zstd go into a cache folder (`--cache`, kept with actions/cache, keyed on `tools/ci.py` and `tools/fetch_zstd.py`; a cold cache only slows the run) |
| [cflite_batch.yml](../.github/workflows/cflite_batch.yml) | by hand only (the schedule of 03:29 and 15:29 UTC was removed on 2026-12-23) | the same for 3 600 s, from `tests/corpus`, nothing kept; the regular long run is on CiNim, below |

The targets are built in the image of
[.clusterfuzzlite/Dockerfile](../.clusterfuzzlite/Dockerfile) (the OSS-Fuzz
`base-builder` image, pinned by digest). `.clusterfuzzlite/build.sh` is one line
that calls `tools/fuzz.py build`, which builds `libzstd.a` from the pinned
source, builds each target with Nim and clang, and writes the seed corpus zip.

**The regular long run is on CiNim** (the maintainer's own CI, trigger `fuzz-ringstore-weekly`), through the
same `tools/fuzz.py` with `--corpus`, `--crashes`, `--cache` and `--junit` (see "By hand"): 3 600 s for the
five targets together, with a corpus that is kept between runs. **Run on 2026-12-27 on CiNim (run `s1_1k3gd7gcdz8`,
ended 03:00 UTC), as reported by the CiNim session, not read by me:** OK, five cases of 721 to 722 s each
(requested 720), no failure, no crash, 63 096 759 runs in all, the corpus restored with 1 493 files and saved with
1 551; the JUnit file was read with an XML parser. **First run, on the runner used before CiNim (Buildbot, since
removed from the cluster on 2026-12-27), on 2026-12-21:** exit 0, the same five cases, 51 409 867 runs, 1 493
corpus files after the merge. A backup of that corpus is kept by the maintainer. **Not run:** a second weekly
run on CiNim, and a run after the cache folder was wiped. Inputs the run finds are copied into `tests/corpus`
by a reviewed pull request.
The ClusterFuzzLite batch above keeps no corpus (it has no storage repository), so it is only a manual extra.

## By hand

Needs `clang` with the libFuzzer runtime, and Nim (`--install-nim DIR` fetches
the pinned one from the `.deb` of a release of [zystem/nim-pkg](https://github.com/zystem/nim-pkg), checked against the SHA-256 in `tools/ci.py`).

```bash
python3 -I tools/fuzz.py --seconds 50 --corpus build/fuzz-corpus --crashes build/fuzz-crashes \
  --cache build/fuzz-cache --junit build/fuzz.xml --install-nim build/nim
```

This is the one entry point every runner calls (CiNim, and a pull request). It builds the five
targets, divides the seconds among them, and for each target `DIR/<target>/`:

| Option | Meaning |
|---|---|
| `--corpus DIR` | outlives the run; an empty folder is seeded from `tests/corpus/<kind>`; at the end it is merged (`-merge=1`) so that it does not grow without end |
| `--crashes DIR` | saved crashes are replayed first with the regression corpus; a new failing input is written here and must become a regression test |
| `--cache DIR` | optional; a folder the runner gives, which outlives the run but may be wiped at any time: the pinned zstd source, `libzstd.a`, the Nim cache and the temporary folder of the corpus merge go here and nowhere else, never into `--corpus`; without it they go to `build/` in the checkout. A wiped cache only makes the next run slower |
| `--junit FILE` | one case per target with `seconds_requested`, `seconds_measured`, `execs`, `corpus_files`; a crash is a failure, a target that did not run is an error |

Exit status 0 only when no target failed and each one measured at least 90 % of its seconds
(`--seconds 0` only replays). Before an AddressSanitizer build it stops when `vm.mmap_rnd_bits` is
above 28. The run uses no network and no token; the build fetches the pinned zstd source before the
fuzzing starts, into `--cache` (`build/deps` without it). `tools/fuzz.py build [--out DIR]` only builds (ClusterFuzzLite calls it).

Run on 2026-12-20 on one machine, 50 s: exit 0, 5 cases with about 10 s each (measured 11.1 to
11.5 s), 8 523 to 434 777 runs per target, no crash; the JUnit file parsed with an XML parser. A fake
target that exits with 77 gave a `failure` case and a missing binary an `error` case.
Run again on 2026-12-20 with `--cache`: exit 0, five cases of about 10 s each; the cache held `zstd`, `fuzz-work` and `merge`, the corpus folder only the five target folders, and nothing was written to `build/deps`.
**Not run:** the merge of a large corpus, and a run on CiNim after the cache folder was wiped.

Long runs (more than half an hour) are not started on a developer machine:
they go to CiNim (above).

## What was run

- **2026-12-17, on a developer machine:** `tools/fuzz.py build` and the earlier `run` for
  each target, 40 s each, with `UBSAN_OPTIONS=halt_on_error=1`: no crash. The
  first runs of the new targets found the two faults above.
- **2026-12-17 and 2026-12-18, in the ClusterFuzzLite image** (`docker build`
  of `.clusterfuzzlite/Dockerfile`, then `compile` as the action runs it, with
  `SANITIZER=address` and with `undefined`): all five targets built with both;
  each ran 60 s on its seed corpus with each sanitizer, exit status 0 (for
  example 2 145 636 runs of `fuzz_codec` and 4 674 569 of `fuzz_peer` with
  `address`, 3 993 981 and 7 814 565 with `undefined`). Before the fixes the
  `undefined` runs of `fuzz_kubelet` and `fuzz_peer` stopped on the faults above.
- **The first run of the earlier `cflite_pr` workflow (ClusterFuzzLite, removed 2026-12-21) on GitHub (2026-12-17, run 50161840602),
  with the block codec alone:** both sanitizers, 300 s, success. The action did
  not find a corpus artifact (`cifuzz-corpus-fuzz_codec`) and started from the
  seeds.
- **Not run:** the workflows with the five targets on GitHub (they start with
  the pull request), the checks of the action itself (`bad-build-check`, the
  report of a crash).
