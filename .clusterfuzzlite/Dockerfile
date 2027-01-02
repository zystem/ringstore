# The image ClusterFuzzLite builds the fuzz targets in (docs/fuzzing.md).
# Pinned by digest (the base-builder image of 2026-12-17, Ubuntu 24.04, clang).
FROM gcr.io/oss-fuzz-base/base-builder@sha256:08dbf6ba37fc7079a554546bf74df8a07e4ebf51365a565ec52e4f237f64b07d
COPY . $SRC/ringstore
COPY .clusterfuzzlite/build.sh $SRC/
WORKDIR $SRC/ringstore
