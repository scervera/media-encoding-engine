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
# SCRATCH_DIR in worker.env may point at another volume. This script must not
# touch it: macOS lets only programs with Full Disk Access (worker-agent) into
# external volumes, not this shell. The agent checks the folder, refuses to
# start while it is missing (an unmounted volume), and creates tmp/ in it.
# launchd tries again every 30 seconds.
export SCRATCH_DIR="${SCRATCH_DIR:-$root/scratch}" LOG_FILE="$root/log/worker.log"
export TMPDIR="$SCRATCH_DIR/tmp"
# Keeps the Mac awake for as long as this process (the agent, after exec) lives.
/usr/bin/caffeinate -is -w $$ &
exec "$root/current/worker-agent"
