#!/usr/bin/env bash
# Builds the Mac worker's whisper.cpp with Metal and downloads its models
# (docs/decisions/0008-transcription.md).
#
#   worker/launchd/build-whisper.sh OUTPUT_DIR
#
# Needs the Xcode command line tools and cmake.
set -euo pipefail
WHISPER_COMMIT=96ec4d9823e9d0211944172da35f9f29134af990   # v1.9.6, as in worker/Dockerfile
MODELS=https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1
VAD_MODELS=https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b

[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "build this on an Apple silicon Mac" >&2; exit 1; }
[ $# -eq 1 ] || { echo "usage: $0 OUTPUT_DIR" >&2; exit 2; }
command -v cmake >/dev/null || { echo "cmake is not installed" >&2; exit 1; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-14.0}
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT

git init -q "$build/src"
git -C "$build/src" fetch -q --depth 1 https://github.com/ggml-org/whisper.cpp "$WHISPER_COMMIT"
git -C "$build/src" -c advice.detachedHead=false checkout -q FETCH_HEAD
[ "$(git -C "$build/src" rev-parse HEAD)" = "$WHISPER_COMMIT" ] || { echo "whisper.cpp is not at $WHISPER_COMMIT" >&2; exit 1; }
# GGML_NATIVE=OFF: the build machine may be newer than the worker.
(cmake -S "$build/src" -B "$build/out" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
   -DGGML_NATIVE=OFF -DWHISPER_BUILD_TESTS=OFF &&
 cmake --build "$build/out" -j "$(sysctl -n hw.ncpu)" --target whisper-cli whisper-vad-speech-segments) \
  >"$build/whisper.log" 2>&1 || { tail -40 "$build/whisper.log" >&2; exit 1; }
install -m 0755 "$build/out/bin/whisper-cli" "$build/out/bin/whisper-vad-speech-segments" "$out/"
if otool -L "$out/whisper-cli" | grep -E '^\s' | grep -vE '^\s+(/usr/lib/|/System/Library/)'; then
  echo "whisper-cli links non-system libraries" >&2; exit 1
fi

model() { # url name sha256
  echo "$3  $out/$2" | shasum -a 256 -c - >/dev/null 2>&1 && return
  curl -fsSL "$1" -o "$out/$2"
  echo "$3  $out/$2" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $2" >&2; exit 1; }
}
model "$MODELS/ggml-large-v3-turbo-q5_0.bin" ggml-large-v3-turbo-q5_0.bin 394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2
model "$VAD_MODELS/ggml-silero-v5.1.2.bin" ggml-silero-v5.1.2.bin 29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf
