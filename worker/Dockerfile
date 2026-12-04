# syntax=docker/dockerfile:1
# Linux worker image. Build from the repository root:
#   docker build -f worker/Dockerfile -t media-engine-worker .
# Run with a read-only root filesystem, a tmpfs or volume for scratch, dropped
# capabilities and no-new-privileges (see docker-compose.yml).
#
# ffmpeg comes from Debian trixie's archive, pinned to an exact version, rather
# than a static build (docs/decisions/0003-ffmpeg-from-debian.md). The version
# pin also pins every libav* library, because Debian makes them depend on the
# exact same version. Bump FFMPEG_VERSION deliberately, after the fixture suite
# passes on it.

ARG GO_VERSION=1.24.7
FROM docker.io/library/golang:${GO_VERSION}-bookworm AS build
WORKDIR /src
COPY worker/go.mod worker/go.sum ./
RUN go mod download
COPY worker/ ./
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/worker-agent ./cmd/worker-agent

FROM docker.io/library/debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
ARG FFMPEG_VERSION=7:7.1.5-0+deb13u1
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y ca-certificates "ffmpeg=${FFMPEG_VERSION}" && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/* && \
    # Fail the build if the filters the encode stage needs are missing.
    for filter in zscale tonemap yadif loudnorm fps scale; do \
      ffmpeg -hide_banner -filters 2>/dev/null | grep -q " ${filter} " || { echo "ffmpeg lacks ${filter}"; exit 1; }; \
    done && \
    ffmpeg -hide_banner -encoders 2>/dev/null | grep -q libx264 && \
    useradd --system --uid 65532 --home-dir /nonexistent --shell /usr/sbin/nologin worker
COPY --from=build /out/worker-agent /usr/local/bin/worker-agent
ENV SCRATCH_DIR=/scratch
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/worker-agent"]
