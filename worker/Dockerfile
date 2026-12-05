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

FROM docker.io/library/debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS whisper
RUN apt-get update -qq && apt-get install --no-install-recommends -y ca-certificates cmake g++ git make
# v1.9.6, as in worker/launchd/build-whisper.sh. GGML_NATIVE=OFF: the image runs on
# other machines than the one that built it.
ARG WHISPER_COMMIT=96ec4d9823e9d0211944172da35f9f29134af990
ARG TARGETARCH
RUN git init -q /src && cd /src && \
    git fetch -q --depth 1 https://github.com/ggml-org/whisper.cpp ${WHISPER_COMMIT} && git checkout -q FETCH_HEAD && \
    [ "$(git rev-parse HEAD)" = "${WHISPER_COMMIT}" ] && \
    cmake -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF \
      -DWHISPER_BUILD_TESTS=OFF $([ "${TARGETARCH}" != arm64 ] || echo -DGGML_CPU_ARM_ARCH=armv8.2-a+dotprod+fp16) && \
    cmake --build build -j "$(nproc)" --target whisper-cli whisper-vad-speech-segments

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
# ADD --chmod would also apply to a directory it creates.
RUN mkdir -p /opt/whisper
# A small model: CPU transcription is the fallback for the Mac's. The worker
# transcribes only when WHISPER_MODEL and WHISPER_VAD_MODEL are set.
ADD --chmod=0644 --checksum=sha256:ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small-q5_1.bin /opt/whisper/
ADD --chmod=0644 --checksum=sha256:29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf \
  https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v5.1.2.bin /opt/whisper/
COPY --from=whisper /src/build/bin/whisper-cli /src/build/bin/whisper-vad-speech-segments /usr/local/bin/
COPY --from=build /out/worker-agent /usr/local/bin/worker-agent
ENV SCRATCH_DIR=/scratch
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/worker-agent"]
