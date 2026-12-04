#!/usr/bin/env bash
# Encoder benchmark for this machine: speed, bitrate and VMAF per rung, then
# throughput by number of slots (the basis for MAX_CONCURRENT_ENCODES). Prints
# Markdown; results live in docs/benchmarks/.
#
#   FFMPEG=/path/to/worker/ffmpeg scripts/benchmark-encode.sh VIDEO
#
# Use 1-2 minutes of real 1080p camera footage, keep a laptop plugged in, and close
# other heavy apps. VMAF_FFMPEG is an ffmpeg with libvmaf (Homebrew's has it); the
# worker's own build does not.
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 VIDEO [encode-bench flags]" >&2; exit 2; }
video=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
shift
cd "$(dirname "$0")/.."
ffmpeg=${FFMPEG:-ffmpeg}
ffprobe=${FFPROBE:-$(dirname "$(command -v "$ffmpeg")")/ffprobe}
vmaf=${VMAF_FFMPEG:-}
rungs=$(mktemp)
trap 'rm -f "$rungs"' EXIT
# The same table the API plans with, for a 16:9 source.
ruby -rjson -e '
  require "./api/app/services/pipeline/plan_builder"
  puts Pipeline::PlanBuilder::RUNGS.map { |r|
    r.merge("width" => (r["height"] * 16 / 9.0 / 2).round * 2, "bufsize_k" => r["maxrate_k"] * 2)
  }.to_json' > "$rungs"
cd worker
caffeinate=$(command -v caffeinate || true)
${caffeinate:+caffeinate -is} go run ./cmd/encode-bench -source "$video" -rungs "$rungs" \
  -ffmpeg "$ffmpeg" -ffprobe "$ffprobe" -vmaf-ffmpeg "$vmaf" "$@"
