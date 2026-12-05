# Implementation plan: Media Encoding Engine

Source: the "Media Processing Engine" Notion page (build spec updated 2026-12-04, the captions and transcript handoff spec, and the Stream inventory). This plan turns that spec into ordered, testable work for this repository. The spec is authoritative except where the decisions in section 1 change or settle it. Those decisions were made with the owner on 2026-12-04.

App-side work that the decisions create is tracked in Notion: "IGLESIUM changes required for the video engine cutover" (a child of the Media Processing Engine page).

Repository state at planning time: empty (only `.gitignore`). The spec's `video-engine/` monorepo maps to the root of this repository.

---

## 1. Decisions (settled 2026-12-04)

| # | Topic | Decision | Effect on the build |
| --- | --- | --- | --- |
| D1 | Uploads | **URL ingest only.** IGLESIUM's browser uploads straight to IGLESIUM's own R2 bucket with presigned multipart uploads, then the app calls `/stream/copy` (or `POST /v1/videos`) with a presigned GET URL. | The engine builds no upload endpoints (no multipart `POST /stream`, no tus, no `direct_upload`) and never gets write access to IGLESIUM's bucket. Duration limits are enforced at probe. |
| D2 | Stream webhook signature | **Match Cloudflare:** `sig1 = HMAC-SHA256(time + "." + raw_body)`. | IGLESIUM fixes its verifier if it really hashes body-then-time (on the Notion page). |
| D3 | Playback hosts | IGLESIUM reads `VIDEO_PLAYBACK_HOSTS` (comma-separated; the first entry is primary) for URL building, URL detection and its CSP. | The edge Worker serves both Stream URL shapes (`/{uid}/...` and `/{token}/...`) on the engine's domain. |
| D4 | Thumbnail `time` / `height` | **Exact frames on demand.** On a cache miss the edge Worker asks the engine for a frame. A `frame` work item extracts it from the best available rendition and stores it. Later requests are served from cache. | New `frame` stage and an edge-to-API path (`POST /internal/v1/frames`, authenticated with an edge secret). Time is rounded to the nearest second. Height is capped at the source height and snapped to a fixed set (for example 180, 360, 720, 1080). A per-video cap on distinct frames prevents abuse. |
| D5 | Delivered-minutes analytics | **Engine-native usage API for viewing analytics, not billing.** All playback, public videos included, goes through the edge Worker. The Worker logs segment requests to Workers Analytics Engine. `GET /v1/usage` queries Analytics Engine's SQL API. No GraphQL shim. | Public videos no longer bypass the Worker. Sampling is acceptable. If billing is needed later, add Queue → Postgres `usage_events`. IGLESIUM rewrites `Cloudflare::StreamAnalyticsClient` to call `GET /v1/usage`. |
| D6 | Transcript webhook contract | **Follow the build spec.** The envelope carries `run_id`, and the app dedupes on it. `data` also carries `language`, `model` and `duration_seconds` for transcript events. No artifact URLs in payloads (fetch them with `GET /v1/videos/:id/artifacts/:kind`). No `callback_url`. | — |
| D7 | Audio artifact | **Listening quality:** `audio.m4a` is AAC-LC stereo, 48 kHz, 128 kbps, with the same `loudnorm` as the HLS audio. | The 16 kHz mono WAV for Whisper stays in scratch only. |
| D8 | Worker agent language | **Go.** One static binary per platform (darwin/arm64, linux/amd64 and arm64). ffmpeg, ffprobe, whisper.cpp and MLX (if it wins) run as external processes with argument arrays. | The worker protocol gets a versioned JSON Schema in `docs/`. Go client types are generated from `docs/openapi.json`. |
| D9 | Kamal topology | **Two Kamal configs:** `api/config/deploy.yml` (web, control) and `worker/config/deploy.yml` (`video-engine-worker`), each with its own image and release cadence. | — |
| D10 | Remux fast path | **Agreed.** When the probe finds H.264 High/Main `yuv420p` ≤ 30 fps with keyframes ≤ 6 s apart and AAC audio, at a height equal to a rung, that rung is repackaged into CMAF with `-c copy`. Gated by a tenant flag. | — |
| D11 | OpenAPI | **rswag.** `docs/openapi.json` is generated from request specs, and CI fails if it is stale. | — |
| D12a | Originals retention (IGLESIUM) | **Keep forever, move to R2 Infrequent Access after 30 days.** | IGLESIUM-side lifecycle rule (on the Notion page). |
| D12b | Chromecast | **Engine is Cast-ready in v1. The player's Cast button comes later.** | CORS on the playback domain allows Google's Cast receiver origins. Playback test on a real Chromecast (Default Media Receiver, fMP4 HLS, seek, ABR, signed token, VTT). |
| D12c | Burst workers | **Cloudflare Containers** as the first `Provisioner` adapter. | `standard-4` (4 vCPU, 12 GiB, 20 GB disk), about $0.40/h when CPU-bound. Sources over about 6 GB (or the scratch-disk rule's limit for the provisioned disk) route to the Mac. Each outbound request body is capped at 100 MiB, so multipart parts must be smaller. Lifecycle spike at M8 (run-time limits, eviction, Durable Object startup, real x264 speed). The interface stays generic so Hetzner can be added. |
| D13 | Output bucket and domain | A dedicated R2 bucket in **IGLESIUM's existing Cloudflare account**: `iglesium-video-engine` (prod) and `iglesium-video-engine-staging` (R2 contract tests), default location, prefix `video-engine/`, bucket-scoped token. Playback domain **`media.iglesium.com`**. | `media.iglesium.com` is the first entry in IGLESIUM's `VIDEO_PLAYBACK_HOSTS`. |

Environment: Cloud sessions for this repository use the personal environment `media-encoding-engine` (Default network plus `developers.cloudflare.com`), so Cloudflare docs can be checked during the build.

---

## 2. Target repository layout

```
api/                    Rails 8 API-only app (Postgres, Solid Queue, rswag, Rack::Attack, Lograge)
  app/controllers/v1/             native API (incl. usage)
  app/controllers/stream_compat/  /compat facade
  app/controllers/internal/v1/    worker protocol + edge frame requests
  app/controllers/admin/v1/       off unless ADMIN_API_ENABLED
  app/jobs/                       webhook delivery, finalize, sweepers, provisioner/scaler
  app/services/                   probe/plan builder, master playlist writer, tokens,
                                  ssrf guard, webhooks, stream_compat mappers, storage,
                                  usage (Analytics Engine SQL client), provisioners/
  lib/tasks/engine.rake           tenant / api_key / worker / signing_key / compat_webhook tasks
  config/deploy.yml               Kamal: web, control
  Dockerfile
worker/                 Go module
  cmd/worker-agent/               main
  internal/protocol/              client generated from docs/openapi.json (internal endpoints)
  internal/runner/                claim loop, leases, heartbeats, scratch, concurrency
  internal/stages/                fetch, probe, encode, publish, assets, audio, transcribe, frame
  internal/transcribe/            whisper.cpp, mlx (benchmark), hosted
  internal/ssrf/                  pinned-IP HTTP client shared by fetch
  launchd/                        plist + install script (dedicated user, pinned release)
  config/deploy.yml               Kamal: video-engine-worker
  Dockerfile                      Linux image: pinned static ffmpeg, whisper.cpp CPU
  container/                      Cloudflare Containers image + Durable Object launcher (M8)
edge/                   Cloudflare Worker (TypeScript): HMAC + RS256 JWT, Stream-style routes,
                        on-demand frame fallback, Analytics Engine logging, CORS; wrangler config
infra/                  R2 buckets, CORS (IGLESIUM + Cast receiver), lifecycle, DNS for media.iglesium.com
fixtures/               small media (generated by script where possible) + checksums
scripts/                setup, garage-bootstrap, fixture generation, benchmarks
docs/                   openapi.json, worker-protocol.schema.json, transcript.schema.json,
                        stream-inventory.md, benchmarks/, decisions/, runbooks/
docker-compose.yml      api, jobs, postgres, cloudflared; profile dev/ci adds garage + linux worker
.github/workflows/      ci.yml (api, worker, edge, pipeline-on-garage), r2-contract.yml (manual/nightly)
```

---

## 3. Milestones

Each milestone is a thin vertical slice that ends in a demonstrable state. Milestones that need the Mac Studio are marked **[Mac]**, and those that need a physical device are marked **[Device]**. They cannot be completed in CI or in a cloud container.

### M0: Foundations

- A Rails 8 API app in `api/`. Pin Ruby in `.ruby-version` and Rails in `Gemfile.lock`. Postgres and Solid Queue (`bin/jobs`).
- Migrations for the full data model from the spec: `tenants`, `api_keys`, `videos`, `processing_runs`, `work_items`, `stage_runs`, `workers`, `renditions`, `artifacts`, `signing_keys`, `webhook_endpoints`, `webhook_deliveries`, `usage_events`. Every customer table carries `tenant_id`. Public ids are prefixed random strings (`vid_`, `run_`, `evt_`, `ten_`). `compat_uid` is 32 hex characters. Add an index on `work_items (status, available_at)`. `artifacts.kind` also allows `frame` (D4).
- Video status as an explicit state machine (an allowed-transitions table), so an illegal transition raises.
- Auth: Bearer API keys (stored as prefix plus digest, with `native`/`compat` scopes) and worker tokens (which reach only `/internal/v1`). One shared error shape. Cursor pagination. `Idempotency-Key` storage (24 h).
- `GET /healthz` and `GET /readyz`.
- Rake tasks: `engine:tenant:create`, `engine:api_key:create`/`revoke`, `engine:worker:create`, plus stubs for `engine:signing_key:rotate`/`import` and `engine:compat_webhook:set`. Seed a tenant from `BOOTSTRAP_TENANT_NAME`. The seed prints no secrets.
- `docker-compose.yml` with a dev/ci profile that adds Garage. `scripts/garage-bootstrap.sh`.
- Storage adapter (`aws-sdk-s3`) with explicit `Content-Type`/`Cache-Control` on every put.
- Go module skeleton in `worker/` with lint and test in CI.
- CI: RSpec, RuboCop, `go test`, `go vet`, the edge Worker's tests, and Garage as a service. rswag writes `docs/openapi.json`, with a staleness check.
- Lograge JSON logs with presigned query strings redacted.

**Exit:** `docker compose --profile dev up` boots. A CLI-created key authenticates. Health endpoints pass. CI is green.

### M1: One rung end to end (software, Linux worker)

- `POST /v1/videos` (validation, tenant-default feature merge, `external_ref` dedupe, returns `202`), `GET /v1/videos/:id`, `GET /v1/videos`, `PATCH`.
- Plan builder service: probe JSON → normalized media info → ladder → per-rung args plus normalization flags (VFR→CFR at 24/25/30 capped at 30, `yadif` only when interlaced, rotation, HDR tone-map flag, has-audio / audio-only).
- Work item graph per run: `fetch → probe → encode(rung) → publish(rung)`, with dependencies released as they complete.
- Worker protocol under `/internal/v1`: `claim` (25 s long poll, `FOR UPDATE SKIP LOCKED`, `requires` matched against capabilities, priority first-rung > other rungs > assets > backfill, then oldest first), `heartbeat` (120 s lease, progress), `complete` (`409` on an expired lease), `fail`, and `workers/ping`. A lease sweeper requeues with `attempts + 1`. Write `docs/worker-protocol.schema.json` with a protocol version header.
- Go worker agent: claim loop, a scratch directory per item removed with `defer` plus a periodic sweeper, a heartbeat goroutine, and these stages:
  - `fetch`: SSRF-safe client, Range resume, size cap enforced while streaming, free disk ≥ 3× size.
  - `probe`: ffprobe.
  - `encode`: x264 single rung, CMAF HLS with 6 s segments. Parse `-progress`. An uploader goroutine pushes each segment as it closes.
  - `publish`: rung playlist uploaded only after all its segments.
- Deterministic output paths `{prefix}{tenant}/{video}/{run}/hls/...`. Idempotent skip using the stage row plus `HEAD`.
- Linux worker Dockerfile: pinned static ffmpeg verified by checksum, read-only root, tmpfs scratch, dropped capabilities, `no-new-privileges`.
- `scripts/make-fixtures.sh` (1080p H.264, VFR, rotated, interlaced, no-audio, audio-only, corrupt, long-silence). The HDR fixture is recorded separately.

**Tests:** plan builder units, protocol request specs (claim, lease expiry, reclaim, duplicate complete, crashed worker), and Go stage tests. The pipeline spec runs a short fixture end to end on Garage.

**Exit:** a video created over the API ends with a playable single-rung HLS on Garage, encoded by the containerized Go worker.

**Done.** Built as planned with four refinements, each recorded in [`docs/decisions/`](decisions/README.md): fetch and probe share one work item (0001); publish is a control-plane job rather than a worker stage (0002); the Linux image uses Debian's ffmpeg 7.1.5 pinned by version instead of a static build (0003); and claims carry a short acknowledgement lease, so a claim lost to a restarting worker is requeued in about 20 s without using an attempt (0004). The HDR fixture is generated by `make-fixtures.sh` (PQ test pattern). `scripts/pipeline-test.sh` is the end-to-end check.

### M2: Mac worker and hardware encode **[Mac]**

- `worker/launchd/`: plist (`KeepAlive`, log rotation), and an install script that creates a dedicated low-privilege user, installs a pinned binary release, documents `pmset` settings and adds the outbound-only firewall rule.
- Pinned ffmpeg with VideoToolbox, verified by checksum. Capability detection (`videotoolbox`, `metal_whisper`, cores, free disk).
- VideoToolbox path: `-allow_sw 0`, `-hwaccel videotoolbox` when supported, the spec's bitrate table, `-force_key_frames` every 6 s. **Verify forced keyframes in the pinned build** by checking that segments align across rungs.
- Benchmarks into `docs/benchmarks/`: speed ratio per rung, the concurrency plateau, and VMAF against x264 on sermon fixtures. Set a VMAF floor per rung. Rungs that miss it get more bitrate or x264.
- Concurrency setting per worker, set from the benchmark.

**Exit:** benchmark doc committed. The Mac agent and the Linux worker share one queue.

**Built on a MacBook Pro (M4 Pro).** A native Mac agent and the Linux worker shared one queue, and a ladder with rungs from both lined up exactly. See decisions 0005 and 0006, the [benchmark](benchmarks/2026-12-04-m4-pro-encode.md) and the [runbook](runbooks/mac-worker.md). Left for the Mac Studio (January 2027): run `install.sh` for the first time, confirm VideoToolbox works for the launchd user, and re-run the benchmark, with real sermon footage.

### M3: Full ladder and progressive publishing

- Fast lane: the first rung publishes a master listing only that rung, and the video becomes `playable`. The remaining rungs run in parallel. Each publish rebuilds the master. The last one makes the video `ready`.
- Master playlist writer: `BANDWIDTH` (peak), `AVERAGE-BANDWIDTH`, `RESOLUTION`, `FRAME-RATE` and `CODECS` from the output, plus `#EXT-X-INDEPENDENT-SEGMENTS`. `max-age=30` until ready, then `300`.
- Remux fast path (D10), behind a tenant flag.
- Normalization completed: two-pass `loudnorm`, HDR→SDR tone-map (or a clear rejection), audio-only HLS (`kind: audio`), and no-audio handling (`has_audio: false`).
- `assets` stage: poster, thumbnails, sprite and sprite VTT.
- `finalize` control job. Per-video timeline in `GET /v1/videos/:id`.

**Tests:** playlist writer units, a progressive-master pipeline spec, a segment alignment check across rungs, and the remux path on a matching fixture. Manual check in hls.js and Safari on macOS and iOS (`docs/runbooks/playback-check.md`).

**Exit:** acceptance criteria 2 and 3.

**Built.** The playback checks pass in Chrome, and in Safari on macOS and iOS ([runbook](runbooks/playback-check.md)). Decision 0007 refines the remux fast path (D10) and lets thumbnails fail without failing the video.

### M4: Audio and transcription

- `audio` stage released right after the probe: 16 kHz mono WAV into scratch. When requested, it also writes `audio.m4a` (AAC-LC stereo, 48 kHz, 128 kbps, with `loudnorm`, per D7).
- `Transcriber` interface in Go. Adapters: whisper.cpp with Metal on the Mac (large-v3-turbo class model, Core ML optional), whisper.cpp on CPU in Linux (smaller or quantized model), Hosted (by config; also the fallback), and MLX for the benchmark only.
- **Verify every whisper.cpp flag** against the pinned version. VAD if supported, no-speech thresholds, and a post-check for repeated segments.
- `transcript.json` v1 with `docs/transcript.schema.json`, `words` only on `word_timestamps: true`, and the VTT writer (≤ 2 lines of about 42 characters, 1–7 s cues, no overlap).
- Transcription status on the run. A failure emits `video.transcript.failed` without changing the video status. Webhook `data` includes `language`, `model` and `duration_seconds` (D6).
- **[Mac]** Benchmark a 45-minute sermon, alone and while encoding, recorded to `docs/benchmarks/`.

**Exit:** acceptance criterion 4.

**Built.** See decision 0008 and the [benchmark](benchmarks/2026-12-04-m4-pro-transcribe.md): 45 minutes of speech in about 2 minutes on an M4 Pro, and 2.4 while encoding. Left for the Mac Studio: re-run it with real sermon footage. Transcript events are queued; M6 delivers them.

### M5: Delivery, tokens, frames and analytics

- `infra/`:
  - Buckets `iglesium-video-engine` and `iglesium-video-engine-staging`.
  - Bucket-scoped tokens.
  - CORS for `GET`/`HEAD` with `Range`, allowing IGLESIUM's origins **and Google's Cast receiver origins** (D12b).
  - A lifecycle rule that aborts multipart uploads after 7 days.
  - **`media.iglesium.com`** routed to the edge Worker.
- **All playback goes through the edge Worker** (D5). Public videos skip the token check, and signed videos require one. The Worker reads through the R2 binding and caches by object path without the token.
- Index objects `index/{video_id}.json` and `index/uid/{compat_uid}.json`.
- Native HMAC tokens (two active secrets, 6 h TTL). Endpoints `POST /v1/videos/:id/playback_tokens`, `GET /v1/videos/:id/playback` and `GET /v1/videos/:id/artifacts/:kind`.
- **On-demand frames (D4):**
  - Route: `/{uid-or-token}/thumbnails/thumbnail.jpg?time=&height=` and a native equivalent.
  - Cache miss: the Worker checks `frames/t{sec}_h{h}.jpg` in R2. If the object is missing, it calls `POST /internal/v1/frames`, authenticated with an edge secret.
  - The API creates a high-priority `frame` work item and waits for it (or the Worker returns the poster with a short `max-age` and the frame fills in later; pick after measuring latency).
  - Requests are normalized and capped as in D4.
- **Analytics (D5):** the Worker writes one Analytics Engine data point per segment request (tenant, video, run, rung, segment duration, a coarse viewer-session key, country). `GET /v1/usage?video_id=&from=&to=&group_by=day` queries the Analytics Engine SQL API and returns minutes viewed, adjusted for sampling.
- Cache headers per the spec table, asserted in the pipeline spec.
- **[Device]** Chromecast check: Default Media Receiver plays a signed fMP4 HLS stream from `media.iglesium.com` with seek, ABR and a VTT track.

**Exit:** acceptance criterion 5. The R2 staging contract suite passes. The usage endpoint returns minutes for a test playback. The Chromecast check passes.

**Built, not deployed.** Criterion 5 passes on the local stack: `scripts/edge-test.sh`, plus signed playback through the Worker in Chrome and Safari. See decision 0009. Left until the Cloudflare account is set up ([runbook](runbooks/cloudflare.md)): the deploy, the staging bucket suite, minutes from a real playback, and the Chromecast check.

### M6: Webhooks and hardening

- `webhook_endpoints` CRUD with two-secret rotation. Delivery job: `Engine-Signature: t=..,v1=..`, `2xx` within 10 s counts as success, retries at 1m/5m/30m/2h/6h/24h, no redirects, an SSRF check on the target, and the response code plus first 1 KB logged.
- Events: `video.playable`, `video.ready`, `video.failed`, `video.transcript.ready`/`failed`, and `video.deleted`.
- SSRF guard in Ruby (webhooks, source URL validation) and Go (fetch): https only, resolve DNS and reject private, loopback, link-local, CGNAT and metadata ranges for IPv4 and IPv6, connect to the resolved IP, and re-check every redirect hop (or follow none).
- Limits and stable error codes. `source_expired` followed by `PATCH` resumes the run.
- Reprocess (new run prefix) and delete (prefix plus index objects, including cached frames). Sweepers for superseded runs after 7 days, scratch and tombstones.
- Rack::Attack limits per key and per IP. Security event logging.

**Exit:** acceptance criteria 6 and 8.

**Built.** `scripts/lifecycle-test.sh` checks both criteria on the Compose stack. See decision 0010 and [the webhook guide](webhooks.md).

### M7: Stream-compatible API

Build exactly what `docs/stream-inventory.md` lists, after D1 and D5:

| Endpoint | Notes |
| --- | --- |
| `POST /compat/accounts/:account_id/stream/copy` | `url`, `requireSignedURLs`, `meta.name` → create video. Returns the Stream video object. |
| `GET /compat/accounts/:account_id/stream/:uid` | Stream video object (`uid`, `readyToStream`, `status.state`/`pctComplete`/`errorReasonCode`/`errorReasonText`, `duration`, `meta.duration`, `input.width/height`, `thumbnail`, `playback.hls` on `media.iglesium.com`, `requireSignedURLs`, `meta`, `created`, `modified`). |
| `DELETE /compat/accounts/:account_id/stream/:uid` | Delete. |
| `POST /compat/accounts/:account_id/stream/:uid/token` | `exp` → engine-minted RS256 JWT. |
| Not built | Upload endpoints (D1), GraphQL analytics (D5), `/stream` list, `/stream/keys`, `/stream/webhook` (keys and the webhook URL are handled by the admin CLI). |

- Envelope `{result, success, errors, messages}`. Status mapping per the spec.
- Signing keys: `engine:signing_key:rotate` (generates a keypair and prints the private key once) and **`engine:signing_key:import KID=.. JWK=..`**, so IGLESIUM's existing locally minted RS256 tokens keep working. Public JWKs go to `keys/{kid}.json`. The edge Worker verifies `kid`, `sub` = uid, `exp` and `nbf`.
- Stream-format webhook on its own endpoint record: `Webhook-Signature: time=..,sig1=HMAC(time + "." + body)` (D2), sent on ready and error.
- Contract tests: Cloudflare's SDK or raw HTTP against `/compat` with recorded Stream fixtures. Also run the webhook signature through a verifier that implements Cloudflare's documented algorithm.
- `docs/runbooks/iglesium-cutover.md`, cross-referencing the Notion changes page (uploads to R2, `VIDEO_PLAYBACK_HOSTS`, CSP, verifier fix, analytics client, signing key import, re-ingest of old videos).

**Exit:** acceptance criterion 7.

**Built.** `scripts/compat-test.sh` runs Cloudflare's SDK against `/compat` and plays the result. See decision 0011 and the [cutover runbook](runbooks/iglesium-cutover.md).

### M8: Production and burst capacity

- Two Kamal configs (D9). Managed Postgres. Secrets only in Kamal secrets. Backward-compatible migrations. A long `stop_wait_time` for workers, and the Go agent releases its lease on SIGTERM.
- Nightly Postgres backup to the output bucket under a separate prefix, with a restore test.
- Metrics and alerts per the spec. Runbooks: Mac recovery, key and secret rotation, stuck queue.
- **Provisioner (D12c):**
  - `Provisioner` interface (`scale_up(n)`, `scale_down`, cooldown, max) driven by queue depth and the age of the oldest waiting item.
  - First adapter: **Cloudflare Containers.**
  - Start with a spike that proves the Durable Object launch, maximum run time, eviction behavior and real x264 speed on `standard-4`, and record the results in `docs/decisions/`.
  - Burst workers advertise disk capacity, so sources whose scratch needs exceed it are left for the Mac.
  - R2 multipart parts stay below the 100 MiB outbound body cap.
- Final benchmark and acceptance criteria 1 and 9.

---

## 4. Cross-cutting working agreements

- **Verify, don't recall:** check ffmpeg, whisper.cpp, R2, Garage, Kamal, Workers, Analytics Engine, Containers and Stream behavior against the pinned versions and current docs (`developers.cloudflare.com` is reachable from this repo's environment). Record findings in `docs/decisions/NNNN-*.md`.
- Pin everything: Ruby and gems, the Go toolchain and modules, Node and the edge Worker's dependencies, ffmpeg and whisper.cpp builds by checksum, and the Garage image tag.
- Run external tools through argument arrays with `-protocol_whitelist file`. Never use a shell.
- Logs carry `video_id`, `run_id`, `work_item_id`, `worker` and `stage`.
- Keep `docs/openapi.json`, the schemas, `docs/stream-inventory.md` and `docs/benchmarks/` current as part of each milestone's definition of done.

## 5. Main risks

| Risk | Mitigation |
| --- | --- |
| VideoToolbox ignores forced keyframes or misaligns segments | Verify in M2. Fall back to x264 per rung. |
| VideoToolbox quality below x264 at the spec bitrates | VMAF floor per rung. Raise the bitrate or use x264. |
| Garage's S3 gaps hide R2 behavior | R2 staging contract suite from M5. Pipeline suite on both. |
| Whisper looping or slowness when sharing the chip | Benchmark under load. VAD, the repeat check, the hosted fallback. |
| On-demand frame latency or abuse | Normalize and cap requests. Optionally serve the poster first and the frame afterwards. Rate-limit per video. |
| Every playback request now goes through the Worker (D5) | Edge cache keyed by path. Cost is about $0.30 per million requests beyond the included amount (about $0.0002 per viewer-hour). Monitor Worker CPU. |
| Cloudflare Containers lifecycle doesn't suit long jobs | M8 spike first. Leases make eviction safe. The generic Provisioner interface allows Hetzner instead. |
| App-side cutover work (uploads, hosts, analytics, verifier) slips | Tracked on the Notion page. `/compat` contract tests and a cutover runbook. |
| HDR fixture licensing and size | Record a short iPhone HLG clip of a few MB. |
| Mac Studio is a single point of failure | Accepted for the MVP. Recovery runbook. Burst workers drain the queue in software. |

## 6. Immediate next steps

1. Start M0 in this repository on the working branch.
2. Have the Mac Studio available for M2 and the M4 benchmark. M1 runs entirely in containers and CI.
3. IGLESIUM-side work from the Notion page can start in parallel. The D1 uploads change and the D2 verifier fix need nothing from the engine.
