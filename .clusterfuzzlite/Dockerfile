# The image ClusterFuzzLite builds the fuzz targets in (docs/fuzzing.md).
# Pinned by digest (the base-builder image of 2026-12-17, Ubuntu 24.04, clang).
FROM gcr.io/oss-fuzz-base/base-builder@sha256:c9e3165c493e0b43fafd90a46597f518b9f3c62834337e2ba77419c4531c553b
COPY . $SRC/ringstore
COPY .clusterfuzzlite/build.sh $SRC/
WORKDIR $SRC/ringstore
