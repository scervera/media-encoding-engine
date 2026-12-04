# syntax=docker/dockerfile:1
# Linux worker image. Build from the repository root:
#   docker build -f worker/Dockerfile -t media-engine-worker .
# M0 ships the agent only. M1 adds a pinned static ffmpeg build, verified by
# checksum. Run with a read-only root filesystem, a tmpfs or volume for scratch,
# dropped capabilities and no-new-privileges (see docker-compose.yml).

ARG GO_VERSION=1.24.7
FROM docker.io/library/golang:${GO_VERSION}-bookworm AS build
WORKDIR /src
COPY worker/go.mod ./
RUN go mod download
COPY worker/ ./
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/worker-agent ./cmd/worker-agent

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/worker-agent /usr/local/bin/worker-agent
ENV SCRATCH_DIR=/scratch
USER nonroot:nonroot
ENTRYPOINT ["/usr/local/bin/worker-agent"]
