# The image ClusterFuzzLite builds the fuzz targets in (docs/fuzzing.md).
# Pinned by digest (the base-builder image of 2026-12-17, Ubuntu 24.04, clang).
FROM gcr.io/oss-fuzz-base/base-builder@sha256:2746059e813327461cb39b5002d7297e9ee6a7294c8de4413102db192a5b8d5f
COPY . $SRC/ringstore
COPY .clusterfuzzlite/build.sh $SRC/
WORKDIR $SRC/ringstore
