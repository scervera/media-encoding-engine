# 0002. Publish runs on the control plane, not on a worker

**Status:** accepted, M1.

## Context

The spec's publish stage writes the rung playlist after its segments, then
rebuilds and uploads the master playlist. Rung playlists are written by ffmpeg
on the worker; the master playlist depends on every rung of the run.

## Decision

- The worker uploads its rung's segments as they are written, then `init.mp4`,
  then `rendition.json`, and the rung `index.m3u8` last. A listed rung is
  therefore always complete and ends with `#EXT-X-ENDLIST`.
- Completing an encode item records the rendition (values read from the encoded
  output: dimensions, frame rate, CODECS from the `avcC` box, peak and average
  bandwidth from segment sizes) and enqueues `PublishRunJob`.
- `PublishRunJob` (Solid Queue, under a row lock on the run) renders the master
  playlist from the published renditions and uploads it: `max-age=30` until every
  planned rung is published, then `max-age=300`. The first rung makes the video
  `playable`; all rungs make it `ready`.

## Consequences

- No worker needs to know about other rungs, and master writes are serialized.
- `rendition.json` lets a retried encode item whose uploads finished (but whose
  complete call was lost) complete without encoding again.
- Publish has no worker lease, so it does not appear in the work-item queue; its
  `stage_run` shows progress as rungs land.
