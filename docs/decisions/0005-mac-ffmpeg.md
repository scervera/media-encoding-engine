# 0005. The Mac worker's ffmpeg is built from pinned source

**Status:** accepted, M2.

## Context

The Mac needs an ffmpeg with VideoToolbox, libx264 and libzimg (`zscale`, for HDR).
Homebrew's ffmpeg cannot be pinned and changes with every `brew upgrade`. Third-party
static builds add a party to trust.

## Decision

`worker/launchd/build-ffmpeg.sh` builds ffmpeg 7.1.5, the same release as the Linux
image, from the official tarball (pinned SHA-256, recorded after its GPG signature
checked out), with x264 and zimg at pinned git commits. Only macOS system libraries
are linked dynamically. Network support is off: the agent does all transfers. The
build fails if a needed filter or encoder is missing. `package.sh` puts the binaries
in the release tarball, whose checksum `install.sh` verifies.

## Consequences

- Both platforms run the same ffmpeg release. Bump both together.
- It has no libvmaf. Quality benchmarks use a second ffmpeg for scoring only.
- The build is GPL because of x264. It is for internal use and is not distributed.
