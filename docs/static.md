# Static build (musl)

Kind: how-to, with what was run at the end.

The normal build links to glibc and loads `libzstd.so.1` when it starts. A
**static build** has neither: one file, with musl, BearSSL and zstd inside.
It runs in an image with nothing else (`FROM scratch`). zstd is built from
its source release, because no `zstd.h` or `libzstd.a` is needed on the
machine that builds.

## Build

Needs `musl-gcc` (Debian and Ubuntu: package `musl-tools`), `ar`, `nim`
2.4.2 and the nim-bearssl checkout that `tools/ci.py` fetches.

```bash
python3 -I tools/static.py --nim-bearssl build/deps/nim-bearssl
```

Prints, among the compiler lines, and ends with:

```
build/musl/ringstore: static, 2130408 bytes
```

Steps of the tool:

1. `tools/fetch_zstd.py` downloads `zstd-1.5.7.tar.gz` from the release page
   of github.com/facebook/zstd (about 2.4 MB), checks its SHA-256 against
   the value pinned in the script, and unpacks it into `build/deps/zstd`.
   It does nothing when the files are already there.
2. The sources of zstd (`common`, `compress`, `decompress`; no assembly, no
   threads) are compiled with `musl-gcc` and put into `build/musl/libzstd.a`.
3. `nim c` builds with `-d:musl -d:zstdStatic --passL:-static`, the same
   options as the normal release build otherwise (`--mm:orc -d:useMalloc`).
4. The tool reads the ELF headers of the result and fails when it has an
   interpreter or a dynamic section.

`tools/static.py` takes other targets too, for example `tests/t_core.nim`.

## Tests

```bash
python3 -I tools/ci.py --musl
```

builds the binary (`build/ringstore-musl`) and every test program static
against musl and runs them, with the same JUnit XML check as the normal run.
The CI workflow has a job `static` for it. It is a required check of `main`
(since 2026-12-14, with `asan` and `coverage`; before, only `test` and `dco`
were, and a pull request was merged while these three still ran). It needs
`musl-tools` from the package archive: when the archive is down the job fails
and the merge waits until it is run again.

## nim-analyzer

`nim-analyzer` is the static analyser of Nim code of the maintainer (the shared workflow of
[zystem/ci](https://github.com/zystem/ci), pinned by hash in
[nim-analyzer.yml](../.github/workflows/nim-analyzer.yml)). It checks `src/ringstore.nim` and what it
imports on every pull request and every push to `main`; SARIF goes to code scanning and the JUnit XML is kept
as the artifact `nim-analyzer`. It is a required check of `main` (`nim-analyzer / nim-analyzer`, since
2026-12-29). A finding is mended in the code: no rule, file or level is switched off. The nim-bearssl it needs
is fetched by `tools/analyzer_deps.py` at the commit pinned in `ringstore.nimble`. The test code is not analysed.
**Run on 2026-12-29** (analyser 0.3.1): 0 findings; the first run of 2026-12-27 (0.2.0) found seven catches that
did nothing and one false positive, which the analyser's own release 0.3.1 fixed. **Not run:** the tests'
code, and analyser 0.3.2.

## Differences from the glibc build

- `-d:zstdStatic` selects plain `importc` in `src/ringstore/codec.nim`
  instead of `dynlib: "libzstd.so.1"`.
- musl has no `malloc_trim`, so the replica does not hand freed memory back
  with it (the code already skips it under `-d:musl`).
- Names are resolved by musl's own resolver. It reads `/etc/resolv.conf`
  and `/etc/hosts` and does not use `nsswitch.conf`. For `--peer-dns` (a
  headless Service) this is what Kubernetes sets up.

## What was run

**Tests (2026-12-10).** `python3 -I tools/ci.py --musl`, 6 of 6 test programs
passed (74 cases, all with the static binaries, including `t_server` and
`t_repair` over mTLS with threads, and the zstd round trips of `t_core`).

**Home cluster (2026-12-10).** The same 150 s run on the developer machine,
scraping the 6 nodes, for the normal and the static binary:

| What | glibc build | static (musl) build |
|---|---|---|
| exit, scrape errors, late samples | 0, 0, 0 | 0, 0, 0 |
| samples added, bytes written | 6 750, 116 498 | 6 750, 116 498 |
| peak resident memory (`VmHWM`) | 6.4 MiB | 3.2 MiB |
| size of the file | 2.2 MB, and `libzstd.so.1` and glibc | 2.0 MB, nothing else |

The two runs ran at the same time, one scrape each, so the sample values
are the cluster's own; only the counts above are compared.

**Not run:** an image `FROM scratch` in a Pod, `--peer-dns` with the musl
resolver, a long run (hours) for the memory of musl's allocator with several
threads (the read API and repair threads were run only inside the tests),
the CI job `static` on GitHub (the first run is this pull request), other
architectures (aarch64).
