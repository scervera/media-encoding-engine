# Decision records

Choices made during the build that refine or depart from the build spec. Product
decisions D1–D13 are in [implementation-plan.md](../implementation-plan.md).

| # | Decision | Status |
| --- | --- | --- |
| [0001](0001-fetch-and-probe-in-one-work-item.md) | Fetch and probe run in one work item | Accepted (M1) |
| [0002](0002-publish-as-a-control-job.md) | Publish runs on the control plane, not on a worker | Accepted (M1) |
| [0003](0003-ffmpeg-from-debian.md) | Linux worker ffmpeg comes from Debian, pinned, not a static build | Accepted (M1) |
| [0004](0004-claim-acknowledgement.md) | Claimed items get a short lease until the worker acknowledges | Accepted (M1) |
| [0005](0005-mac-ffmpeg.md) | The Mac worker's ffmpeg is built from pinned source | Accepted (M2) |
| [0006](0006-videotoolbox-encode.md) | VideoToolbox encode settings, and what lets encoders share a ladder | Accepted (M2) |
| [0007](0007-remux-and-optional-stages.md) | Copying a source into its rung, and stages that may fail | Accepted (M3) |
| [0008](0008-transcription.md) | How transcription works | Accepted (M4) |
| [0009](0009-edge-delivery.md) | Playback delivery | Accepted (M5) |
| [0010](0010-reprocess-delete-webhooks.md) | Reprocessing, deleting and webhooks | Accepted (M6) |
| [0011](0011-stream-compat.md) | The Stream-compatible API | Accepted (M7) |
| [0012](0012-production.md) | Production: hosting, backups, alerts and burst workers | Accepted (M8) |
