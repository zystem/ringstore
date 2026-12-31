# The image ClusterFuzzLite builds the fuzz targets in (docs/fuzzing.md).
# Pinned by digest (the base-builder image of 2026-12-17, Ubuntu 24.04, clang).
FROM gcr.io/oss-fuzz-base/base-builder@sha256:1adb339640ec21628528c1c83cb714059762cc8e678415aa6b0e8f2129b66501
COPY . $SRC/ringstore
COPY .clusterfuzzlite/build.sh $SRC/
WORKDIR $SRC/ringstore
