#!/bin/sh
# ClusterFuzzLite demands a shell script here; the work is in tools/fuzz.py.
set -eu
cd "${SRC:?}/ringstore" || exit 1
exec python3 -I tools/fuzz.py build --install-nim "${WORK:?}/nim" --out "${OUT:?}"
