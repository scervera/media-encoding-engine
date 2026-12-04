# 0006. VideoToolbox encode settings, and what lets encoders share a ladder

**Status:** accepted, M2.

## Context

A Mac and a Linux worker share one queue, so one video's rungs can come from different
encoders. A player must still be able to switch between them at any segment. Tested with
ffmpeg 7.1.5 on macOS 27.2.

## Decision

- **Forced keyframes work** with `h264_videotoolbox`. `-g` is three segments long: the
  default (12 frames) wastes bits, and a GOP of exactly one segment adds a second keyframe
  just before each forced one when B-frames are on.
- **`-output_ts_offset 0.2` on every rung.** Encoders delay frames differently, and ffmpeg
  shifts each output to avoid negative timestamps, so rungs started up to 45 ms apart.
- **Hardware is checked by encoding a few frames** at startup, not by looking for the
  encoder in the ffmpeg build.
- **A retried item uses x264**, so a source VideoToolbox cannot handle still gets encoded.
- **Untagged HD video is labelled BT.709.** Output is tagged BT.709, and ffmpeg takes
  untagged input for BT.601, so it converted the colours (visibly wrong) at about 90 times
  the CPU cost. This affected M1's x264 encodes too. SD sources are still converted.

## Consequences

- `stages_test.go` checks alignment across encoders and the colour fix on real ffmpeg.
- Anything M1 encoded from an untagged HD source has wrong colours and needs a new run.
