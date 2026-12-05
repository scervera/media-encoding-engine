#!/usr/bin/env bash
# Generates the small synthetic test media in fixtures/ (build spec: "Test
# fixtures"), plus their ffprobe output in api/spec/fixtures/probe/ for the plan
# builder's tests. Real sermon clips and a real phone HDR clip are added by hand
# for the M2 quality checks; these synthetic files cover the code paths.
#
#   scripts/make-fixtures.sh            # needs ffmpeg and ffprobe with libx264
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=fixtures
PROBES=api/spec/fixtures/probe
mkdir -p "$OUT" "$PROBES"

ff() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
tone() { echo "sine=frequency=$1:sample_rate=48000:duration=$2"; }

# Ordinary 1080p H.264 + AAC, 30 fps, 8 s
ff -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=8" -f lavfi -i "$(tone 440 8)" \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p -c:a aac -b:a 64k -shortest "$OUT/h264_1080p.mp4"

# 720p at 29.97 fps (NTSC), 6 s
ff -f lavfi -i "testsrc2=size=1280x720:rate=30000/1001:duration=6" -f lavfi -i "$(tone 330 6)" \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p -c:a aac -b:a 64k -shortest "$OUT/h264_720p_2997.mp4"

# Variable frame rate phone-style clip: 15 fps for 2 s, then 30 fps
ff -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=6" -f lavfi -i "$(tone 550 6)" \
  -vf "select='if(lt(t,2),not(mod(n,2)),1)'" -fps_mode vfr \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p -c:a aac -b:a 64k -shortest "$OUT/vfr_phone.mp4"

# Portrait phone video stored landscape with 90-degree display rotation
# (encode landscape, then remux with only the rotation metadata, as phones write it)
ff -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=5" -f lavfi -i "$(tone 660 5)" \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p -c:a aac -b:a 64k -shortest "$OUT/.rotated_tmp.mp4"
ff -display_rotation 90 -i "$OUT/.rotated_tmp.mp4" -c copy "$OUT/rotated_90.mp4"
rm -f "$OUT/.rotated_tmp.mp4"

# Interlaced (top field first) 1080i-style, 25 fps
ff -f lavfi -i "testsrc2=size=1920x1080:rate=50:duration=4" -f lavfi -i "$(tone 770 4)" \
  -vf "tinterlace=interleave_top,setfield=tff" -flags +ilme+ildct -top 1 \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p -c:a aac -b:a 64k -shortest "$OUT/interlaced_1080i.mp4"

# HDR stand-in: 10-bit with PQ (smpte2084) transfer and BT.2020 tags
ff -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=4" -f lavfi -i "$(tone 880 4)" \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p10le -profile:v high10 \
  -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc \
  -c:a aac -b:a 64k -shortest "$OUT/hdr_pq_1080p.mp4"

# No audio
ff -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=5" \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p "$OUT/no_audio_720p.mp4"

# Audio only
ff -f lavfi -i "$(tone 220 10)" -c:a aac -b:a 64k "$OUT/audio_only.m4a"

# Small source, under 360 lines
ff -f lavfi -i "testsrc2=size=426x240:rate=30:duration=4" -f lavfi -i "$(tone 990 4)" \
  -c:v libx264 -preset veryfast -crf 32 -pix_fmt yuv420p -c:a aac -b:a 64k -shortest "$OUT/small_240p.mp4"

# Long silence (Whisper looping check in M4): 60 s, black, silent audio
ff -f lavfi -i "color=c=black:size=640x360:rate=24:duration=60" -f lavfi -i "anullsrc=r=48000:cl=stereo" \
  -c:v libx264 -preset veryfast -crf 40 -pix_fmt yuv420p -c:a aac -b:a 32k -t 60 "$OUT/silence_60s.mp4"

# Corrupt: a valid header followed by garbage
head -c 4096 "$OUT/h264_1080p.mp4" > "$OUT/corrupt.mp4"
head -c 65536 /dev/urandom >> "$OUT/corrupt.mp4"

# speech.m4a is not synthetic: 20 s of a NASA speech (public domain), kept as it is.

for file in "$OUT"/*.mp4 "$OUT"/*.m4a; do
  name=$(basename "${file%.*}")
  ffprobe -v error -print_format json -show_format -show_streams "$file" > "$PROBES/$name.json" 2>/dev/null || rm -f "$PROBES/$name.json"
done

(cd "$OUT" && sha256sum *.mp4 *.m4a > SHA256SUMS)
echo "Fixtures written to $OUT/ ($(du -sh "$OUT" | cut -f1)); probes in $PROBES/"
