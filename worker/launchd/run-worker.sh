#!/bin/bash
# Started by launchd as _mediaengine. Settings come from worker.env.
set -euo pipefail
root=/usr/local/media-engine
set -a
. "$root/worker.env"
set +a
export FFMPEG_PATH="$root/current/ffmpeg" FFPROBE_PATH="$root/current/ffprobe"
export SCRATCH_DIR="$root/scratch" TMPDIR="$root/scratch/tmp" LOG_FILE="$root/log/worker.log"
mkdir -p "$TMPDIR"
# Keeps the Mac awake for as long as this process (the agent, after exec) lives.
/usr/bin/caffeinate -is -w $$ &
exec "$root/current/worker-agent"
