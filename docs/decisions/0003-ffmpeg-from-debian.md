# 0003. Linux worker ffmpeg comes from Debian, pinned, not a static build

**Status:** accepted, M1. Departs from the spec ("a pinned static ffmpeg build,
verified by checksum").

## Context

The hosts that publish static ffmpeg builds were not reachable from the build
environment, and a static build is one more artifact to mirror and verify.
Debian trixie ships ffmpeg 7.1 with libx264, libzimg (`zscale`, needed for HDR
tone mapping), `tonemap`, `yadif` and `loudnorm`.

## Decision

The worker image is `debian:trixie-slim` (pinned by digest) with
`ffmpeg=7:7.1.5-0+deb13u1` installed from the Debian archive. Debian makes each
libav* package depend on the exact same version, so the pin covers the libraries
too. The image build fails if any required filter or libx264 is missing. The
agent runs as UID 65532 on a read-only root filesystem.

## Consequences

- Reproducible within a Debian point release. When the security archive
  supersedes 7.1.5, the pinned version leaves the mirror and the build fails:
  bump `FFMPEG_VERSION` deliberately after the fixture suite passes on the new
  version (`go test ./internal/stages` inside the image, then
  `scripts/pipeline-test.sh`). Use snapshot.debian.org if an old build must be
  reproduced.
- The image is about 770 MB, larger than a static build, because Debian's ffmpeg
  links many codec libraries. Acceptable for workers; revisit if pulls on
  elastic capacity (D12c) become slow.
- The Mac worker (M2) uses its own pinned build with VideoToolbox; this decision
  covers Linux only.
