#!/usr/bin/env bash
# Builds the Mac worker's pinned ffmpeg and ffprobe from source, with
# VideoToolbox, libx264 and libzimg (docs/decisions/0005-mac-ffmpeg.md).
#
#   worker/launchd/build-ffmpeg.sh OUTPUT_DIR
#
# Needs the Xcode command line tools and pkg-config. Only macOS system libraries
# are linked dynamically.
set -euo pipefail

# Same ffmpeg release as the Linux worker image. The tarball's GPG signature was
# checked against the ffmpeg release key when this checksum was recorded.
FFMPEG_VERSION=7.1.5
FFMPEG_SHA256=de668509caf9e35e3cd162473441fdb29538c6d96ed080292b3cf9e6fc5d558f
# Git commits are content hashes, so they are their own checksum.
X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55   # stable
ZIMG_COMMIT=f819b14e8f39d1282400b0d9543e8ef73c1b2bbd   # release-3.0.6

[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "build this on an Apple silicon Mac" >&2; exit 1; }
[ $# -eq 1 ] || { echo "usage: $0 OUTPUT_DIR" >&2; exit 2; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-14.0}
jobs=$(sysctl -n hw.ncpu)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
prefix=$build/prefix

checkout() { # url commit dir
  git init -q "$3"
  git -C "$3" fetch -q --depth 1 "$1" "$2"
  git -C "$3" -c advice.detachedHead=false checkout -q FETCH_HEAD
  [ "$(git -C "$3" rev-parse HEAD)" = "$2" ] || { echo "$1 is not at $2" >&2; exit 1; }
}

echo "x264 $X264_COMMIT"
checkout https://code.videolan.org/videolan/x264.git "$X264_COMMIT" "$build/x264"
(cd "$build/x264" && ./configure --prefix="$prefix" --enable-static --enable-pic --disable-cli --disable-opencl &&
  make -j"$jobs" && make install) >"$build/x264.log" 2>&1 || { tail -40 "$build/x264.log" >&2; exit 1; }

echo "zimg $ZIMG_COMMIT"
checkout https://github.com/sekrit-twc/zimg.git "$ZIMG_COMMIT" "$build/zimg"
# Compiled directly: zimg's own build needs autotools, and on arm64 it is plain
# C++ with NEON always available.
(cd "$build/zimg" && mkdir obj &&
  find src/zimg -name '*.cpp' -not -path '*/x86/*' -print0 |
    xargs -0 -n1 -P"$jobs" sh -c 'clang++ -std=c++17 -O2 -fPIC -DNDEBUG -DZIMG_ARM \
      -Isrc/zimg -c "$1" -o "obj/$(echo "$1" | tr / _).o"' sh &&
  ar rcs "$prefix/lib/libzimg.a" obj/*.o && cp src/zimg/api/zimg.h "$prefix/include/") >"$build/zimg.log" 2>&1 ||
  { tail -40 "$build/zimg.log" >&2; exit 1; }
cat >"$prefix/lib/pkgconfig/zimg.pc" <<PC
Name: zimg
Description: Scaling, colorspace conversion, and dithering library
Version: 3.0.6
Libs: -L$prefix/lib -lzimg -lc++
Cflags: -I$prefix/include
PC

echo "ffmpeg $FFMPEG_VERSION"
curl -fsSL "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" -o "$build/ffmpeg.tar.xz"
echo "$FFMPEG_SHA256  $build/ffmpeg.tar.xz" | shasum -a 256 -c - >/dev/null
tar -xf "$build/ffmpeg.tar.xz" -C "$build"
# --disable-autodetect keeps Homebrew libraries out. --disable-network: the agent
# downloads and uploads; ffmpeg only ever touches local files.
(cd "$build/ffmpeg-$FFMPEG_VERSION" &&
  PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" ./configure --prefix="$prefix" \
    --disable-autodetect --disable-network --disable-doc --disable-ffplay --disable-debug \
    --enable-gpl --enable-libx264 --enable-libzimg --enable-videotoolbox --enable-audiotoolbox --enable-zlib \
    --pkg-config-flags=--static --extra-libs=-lc++ &&
  make -j"$jobs" && make install) >"$build/ffmpeg.log" 2>&1 || { tail -40 "$build/ffmpeg.log" >&2; exit 1; }

install -m 0755 "$prefix/bin/ffmpeg" "$prefix/bin/ffprobe" "$out/"

# Fail here, not on the first video, if something the encode stage needs is missing.
if otool -L "$out/ffmpeg" "$out/ffprobe" | grep -E '^\s' | grep -vE '^\s+(/usr/lib/|/System/Library/)'; then
  echo "ffmpeg links non-system libraries" >&2; exit 1
fi
filters=$("$out/ffmpeg" -hide_banner -filters 2>/dev/null)
encoders=$("$out/ffmpeg" -hide_banner -encoders 2>/dev/null)
for filter in zscale tonemap yadif loudnorm fps scale; do
  grep -q " $filter " <<<"$filters" || { echo "ffmpeg lacks the $filter filter" >&2; exit 1; }
done
for encoder in h264_videotoolbox libx264 aac; do
  grep -q " $encoder " <<<"$encoders" || { echo "ffmpeg lacks the $encoder encoder" >&2; exit 1; }
done
(cd "$out" && shasum -a 256 ffmpeg ffprobe)
