#!/bin/bash
# Started by launchd as _mediaengine. Settings come from worker.env.
set -euo pipefail
root=/usr/local/media-engine
set -a
. "$root/worker.env"
set +a
export FFMPEG_PATH="$root/current/ffmpeg" FFPROBE_PATH="$root/current/ffprobe"
export WHISPER_CPP_PATH="$root/current/whisper-cli" WHISPER_VAD_PATH="$root/current/whisper-vad-speech-segments"
export WHISPER_MODEL="$root/current/ggml-large-v3-turbo-q5_0.bin" WHISPER_VAD_MODEL="$root/current/ggml-silero-v5.1.2.bin"
export SCRATCH_DIR="$root/scratch" TMPDIR="$root/scratch/tmp" LOG_FILE="$root/log/worker.log"
mkdir -p "$TMPDIR"
# Keeps the Mac awake for as long as this process (the agent, after exec) lives.
/usr/bin/caffeinate -is -w $$ &
exec "$root/current/worker-agent"
