# Media Encoding Engine

A private, self-hosted VOD engine for IGLESIUM. It takes a video source URL and
returns adaptive HLS playback, thumbnails, an audio file and a machine
transcript, with outputs on Cloudflare R2. It replaces Cloudflare Stream.

- Plan and settled decisions: [`docs/implementation-plan.md`](docs/implementation-plan.md)
- Cloudflare Stream usage it must stay compatible with: [`docs/stream-inventory.md`](docs/stream-inventory.md)
- API description (generated): [`docs/openapi.json`](docs/openapi.json), also served at `/v1/openapi.json`
- Worker protocol messages and stage contracts: [`docs/worker-protocol.schema.json`](docs/worker-protocol.schema.json)
- Transcript format: [`docs/transcript.schema.json`](docs/transcript.schema.json)
- Build decisions that refine the spec: [`docs/decisions/`](docs/decisions/README.md)

## Status

M7 is built: `POST /v1/videos` with a presigned source URL runs fetch, probe, the full
ladder as CMAF HLS, a poster and a thumbnail sprite. The video is `playable` after its
first rung and `ready` after the last. Audio-only sources work too, and a source that
already matches a rung can be copied instead of encoded (tenant flag `remux_fast_path`).
On request it also writes a transcript with captions and a listening copy of the audio.
The Mac worker encodes and transcribes in hardware, built and tested on a MacBook Pro;
its install on the Mac Studio is still to do. An edge Worker serves playback, with signed
links, frames on demand and viewing analytics. It is not deployed yet
([runbook](docs/runbooks/cloudflare.md)). Videos can be processed again or deleted, and
[webhooks](docs/webhooks.md) report what happens. `/compat` answers the Cloudflare Stream
calls IGLESIUM makes ([cutover](docs/runbooks/iglesium-cutover.md)). Production deployment
and burst capacity follow in M8
([plan](docs/implementation-plan.md)).

## Layout

| Path | What |
| --- | --- |
| `api/` | Rails 8 API: native `/v1`, worker protocol `/internal/v1`, control jobs (Solid Queue) |
| `worker/` | Go worker agent: claims work items over HTTPS and runs ffmpeg and Whisper |
| `edge/` | Cloudflare Worker that serves all playback (TypeScript) |
| `infra/` | Garage config for dev and CI |
| `scripts/` | Setup, Garage bootstrap, smoke and pipeline tests, fixture generation |
| `fixtures/` | Short test videos for the normalization cases (HDR, interlaced, rotated, VFR, no audio, silence, corrupt) |
| `docs/` | Plan, OpenAPI, Stream inventory, decisions, benchmarks and runbooks |

## Run it locally

Requires Docker with Compose.

```sh
scripts/setup.sh                         # writes .env with fresh random secrets
                                         # (production: scripts/setup.sh production, docs/runbooks/production.md)
export ALLOW_INSECURE_SOURCE_URLS=true   # dev only: sources may come from Garage
docker compose --profile dev up -d       # postgres, garage, api, jobs, linux worker
scripts/garage-bootstrap.sh              # once: layout, dev key, buckets
scripts/smoke-test.sh                    # health, auth, worker check-in, storage
scripts/pipeline-test.sh                 # a fixture through fetch, encode and publish
scripts/lifecycle-test.sh                # a killed worker, reprocessing, deleting, webhooks
```

`scripts/pipeline-test.sh` uploads a fixture to a stand-in for IGLESIUM's bucket
(`iglesium-app-sources-dev`), creates a video from a presigned URL, waits for
its run to finish, then checks the stage timeline, object headers, the playlists and
that ffprobe plays the master playlist. It also checks an audio-only source, a source
copied into its rung, transcripts of speech and silence, and that a corrupt source fails with `invalid_media`. For real
browsers, see [`docs/runbooks/playback-check.md`](docs/runbooks/playback-check.md).

Try it by hand:

```sh
curl -X POST localhost:3000/v1/videos -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" -H "Idempotency-Key: $(uuidgen)" \
  -d '{"source_url": "<presigned GET>", "external_ref": "sermon_8841"}'
curl localhost:3000/v1/videos/vid_... -H "Authorization: Bearer $KEY"
```

The API listens on `http://localhost:3000`. Health: `/healthz` (liveness) and
`/readyz` (database, plus storage when `READYZ_CHECK_STORAGE=true`).

## Admin CLI

There is no public sign-up. Tenants, API keys and worker tokens come from rake
tasks. Secrets are printed once and never stored or logged.

```sh
docker compose exec api bin/rails engine:tenant:create NAME=iglesium
docker compose exec api bin/rails engine:api_key:create TENANT=iglesium LABEL=iglesium-prod SCOPES=native,compat
docker compose exec api bin/rails engine:api_key:list TENANT=iglesium
docker compose exec api bin/rails engine:api_key:revoke PREFIX=<prefix>
docker compose exec api bin/rails engine:worker:create NAME=mac-studio KIND=mac
```

In production the same tasks run with `kamal app exec`.

## Development

API (Ruby 3.4.13, Postgres):

```sh
cd api
bundle install
bin/rails db:prepare
bundle exec rspec                         # tests
bin/rails rswag:specs:swaggerize          # regenerate docs/openapi.json
bundle exec rubocop && bundle exec brakeman
```

Worker (Go, version in `worker/go.mod`):

```sh
cd worker
go test -race ./...                       # stage tests run real ffmpeg on fixtures/ (skipped without it)
go run ./cmd/worker-agent -version
```

The worker needs `ENGINE_API_URL`, `WORKER_TOKEN`, and bucket-scoped storage
credentials (`S3_ENDPOINT`, `OUTPUT_BUCKET`, `R2_ACCESS_KEY_ID`,
`R2_SECRET_ACCESS_KEY`). Optional: `MAX_CONCURRENT_ENCODES`, `SCRATCH_DIR`,
`SOURCE_CACHE_TTL`, `LOUDNORM_I`/`TP`/`LRA`/`DISABLED`, `FFMPEG_PATH`,
`FFPROBE_PATH`, `LOG_FILE`, `VIDEOTOOLBOX_DISABLED`. The Linux image pins ffmpeg
7.1.5 from Debian ([decision 0003](docs/decisions/0003-ffmpeg-from-debian.md)).

On a Mac the agent detects VideoToolbox and encodes in hardware.
`worker-agent -capabilities` prints what it found. Installing it as a service:
[`docs/runbooks/mac-worker.md`](docs/runbooks/mac-worker.md).

`scripts/make-fixtures.sh` regenerates `fixtures/` and the probe JSON used by the
API's plan specs.

Edge Worker (Node 24):

```sh
cd edge
npm ci
npm test                                  # runs in Cloudflare's own runtime, locally
../scripts/edge-test.sh                   # against the running Compose stack
../scripts/compat-test.sh                 # Cloudflare's SDK against /compat
```

## Configuration

See [`.env.example`](.env.example). Output storage defaults to Garage. For R2, set
`S3_ENDPOINT`, `S3_REGION=auto`, `OUTPUT_BUCKET` and an R2 token scoped to that
bucket only.
