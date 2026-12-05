# 0007. Copying a source into its rung, and stages that may fail

**Status:** accepted, M3. Refines D10.

## Context

D10 repackages a source that already matches a rung instead of encoding it. Two things
needed settling. A copied video keeps the source's keyframes, which rarely fall exactly
every 6 seconds (29.97 fps material drifts off that grid), while players expect all rungs
to be cut at the same places. And copying the audio too would leave that rung at a
different loudness from the others.

## Decision

- With the tenant flag `remux_fast_path`, the fetch stage lists an H.264 source's keyframes
  and returns where ffmpeg's HLS muxer would cut it. **The encoded rungs force their
  keyframes at those times**, so every rung lines up to within a frame.
- **Only the video is copied.** Audio is always encoded, with the same `loudnorm` as the
  other rungs. D10's condition that the source audio is AAC is therefore not needed.
- Added to D10's conditions: constant frame rate, square pixels, no rotation, BT.709 or
  untagged, and a bitrate no higher than the rung's VideoToolbox maximum. Without the last
  one, a 40 Mbps phone video would be published as it is.
- The copied rung runs first, because it takes seconds. A failed copy is retried as an
  ordinary encode.
- **Thumbnails may fail** without failing the video. The stage shows as failed in the
  timeline. `ready` waits for the rungs only; the run ends (`finalize`) when all work has.

## Consequences

- Segments of such a run can be longer than 6 seconds, up to just under 12 when the
  source's keyframes are 6 seconds apart.
- The keyframe scan reads the whole source file once. It only happens with the flag on.
