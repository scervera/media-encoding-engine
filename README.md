# Media Encoding Engine

A private, self-hosted VOD engine for IGLESIUM. It takes a video source URL and
returns adaptive HLS playback, thumbnails, an audio file and a machine
transcript, with outputs on Cloudflare R2. It replaces Cloudflare Stream.

- Plan and settled decisions: [`docs/implementation-plan.md`](docs/implementation-plan.md)
- Cloudflare Stream usage it must stay compatible with: [`docs/stream-inventory.md`](docs/stream-inventory.md)
- API description (generated): [`docs/openapi.json`](docs/openapi.json), also served at `/v1/openapi.json`

## Layout

| Path | What |
| --- | --- |
| `api/` | Rails 8 API: native `/v1`, worker protocol `/internal/v1`, control jobs (Solid Queue) |
| `worker/` | Go worker agent: claims work items over HTTPS and runs ffmpeg and Whisper |
| `infra/` | Garage config for dev and CI; R2, CORS and DNS config arrive in M5 |
| `scripts/` | Setup, Garage bootstrap, smoke test |
| `docs/` | Plan, OpenAPI, Stream inventory, and later benchmarks and runbooks |

## Run it locally

Requires Docker with Compose.

```sh
scripts/setup.sh                         # writes .env with fresh random secrets
docker compose --profile dev up -d       # postgres, garage, api, jobs, linux worker
scripts/garage-bootstrap.sh              # once: layout, dev key, buckets
scripts/smoke-test.sh                    # end-to-end check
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
go test ./...
go run ./cmd/worker-agent -version
```

## Configuration

See [`.env.example`](.env.example). Output storage defaults to Garage. For R2, set
`S3_ENDPOINT`, `S3_REGION=auto`, `OUTPUT_BUCKET` and an R2 token scoped to that
bucket only.
