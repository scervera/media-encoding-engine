# Implementation plan: Media Encoding Engine

Source: the "Media Processing Engine" Notion page (build spec updated 2026-12-04, the captions and transcript handoff spec, and the Stream inventory). This plan turns that spec into ordered, testable work for this repository. When the spec and this plan disagree, the spec wins. The exceptions are the items under **Decisions needed before or during the build**, which the owner should settle.

Repository state at planning time: empty (only `.gitignore`). The spec's `video-engine/` monorepo maps to the root of this repository.

---

## 1. Decisions needed before or during the build

The spec leaves these open, or the Stream inventory and the captions spec contradict the build spec. Each one lists the default this plan assumes, so work can start without waiting.

| # | Issue | Why it matters | Default this plan assumes | Needed by |
| --- | --- | --- | --- | --- |
| D1 | **Uploads vs. URL-only ingest.** The build spec ingests only presigned source URLs. The inventory shows IGLESIUM also uses `POST /stream` (multipart), tus `POST /stream?direct_user=true` + `PATCH`, and `POST /stream/direct_upload`. | A switch that only changes the base URL and credentials is not possible unless the engine accepts bytes. | IGLESIUM changes its upload paths to upload into its own bucket and then call `/stream/copy`, before cutover. The engine implements only `copy`. The fallback, if the owner refuses: a `/compat` upload endpoint that writes to a staging prefix in the output bucket and then creates a video from a presigned URL to that prefix. | M7 |
| D2 | **Stream webhook signature input.** The build spec says `sig1 = HMAC(time + "." + body)`, which matches Cloudflare's docs. The inventory says IGLESIUM checks `HMAC("{raw body}.{time}")`. | If the engine signs Cloudflare's way and the app checks the other way, every webhook is rejected. | Check the IGLESIUM verifier code. If it really checks body-then-time, that is a latent bug in the app (it only runs when the secret is set). Fix the app, and have the engine sign Cloudflare's way. | M7 |
| D3 | **Playback hosts.** IGLESIUM detects Stream URLs by host substring (`cloudflarestream.com`, `videodelivery.net`), and its CSP allows only those hosts. It also builds `customer-{account_id}.cloudflarestream.com/...` and `videodelivery.net/{token}/...` URLs itself. | Changing only the API base URL is not enough. The app must also learn the engine's playback host. | Add a `STREAM_PLAYBACK_HOST` setting to the app, extend its host detection and CSP, and have the edge Worker accept both URL shapes under the engine domain. | M7 |
| D4 | **Thumbnail parameters.** The app requests `/thumbnails/thumbnail.jpg?time={t}s&height=720`. The engine produces one poster plus a sprite. | A frame at an arbitrary time needs on-demand extraction. | v1 returns the poster for any `time`, picks the closest sprite tile when `time` is set, and ignores `height` above the poster size. Raise this if the poster-frame feature needs exact frames. | M5/M7 |
| D5 | **Delivered-minutes usage** (GraphQL `streamMinutesViewedAdaptiveGroups`). | The engine sees no playback traffic. Only the edge does. | The edge Worker logs segment requests to Workers Analytics Engine. `GET /v1/usage` and a `/compat/graphql` shim answer that single query. If this is too heavy, the app reads Cloudflare zone analytics directly. | M7 (optional in v1) |
| D6 | **Transcript webhook shape.** The captions spec (Part C) puts artifact URLs, `job_id`, `language`, `model` and `duration_seconds` in `video.transcript.ready`, and adds `callback_url` and `idempotency_key` to the request body. The build spec says there are no artifact URLs in payloads, uses `run_id`, and configures webhooks through `webhook_endpoints` plus an `Idempotency-Key` header. | This is the engine-to-app contract, and both specs claim to define it. | Follow the build spec: the envelope carries `run_id` (the app dedupes on `run_id` in place of `job_id`), and the app fetches artifact URLs from `GET /v1/videos/:id/artifacts/:kind`. Add `language`, `model` and `duration_seconds` to `data` for transcript events, which costs nothing. No `callback_url`. | M4/M6 |
| D7 | **Audio artifact format.** Part C says `audio.m4a` is 16 kHz mono. The build spec says a "small `audio.m4a`" and uses 16 kHz PCM for the transcriber. | Downstream consumers. | `audio.m4a`: AAC-LC, mono, 16 kHz, 32–48 kbps. The PCM WAV stays in scratch only. | M4 |
| D8 | **Worker agent language.** The spec says `bin/worker-agent` and `lib/stages/` but does not name a language. | The packaging for launchd and the Linux image depends on it. | Ruby (shared models of the protocol, one toolchain). It packages a pinned Ruby on the Mac via a self-contained install script. Reconsider Go if Ruby startup or packaging becomes a problem. | M1 |
| D9 | **Kamal worker role image.** The spec's `deploy.yml` runs `bin/worker-agent` on the API image, but the repo layout gives the worker its own Dockerfile. Kamal builds one image per service. | Deploy topology. | Use two Kamal configs: `api/config/deploy.yml` (web, control) and `worker/config/deploy.yml` (service `video-engine-worker`), each with its own image. Verify against current Kamal docs. | M8 |
| D10 | **"Remux fast path"** appears in M3 but is defined nowhere. | Scope. | When the probe finds H.264 High/Main `yuv420p` ≤ 30 fps with keyframes ≤ 6 s apart and AAC audio, at a height equal to a rung, that rung is produced by `-c copy` repackaging into CMAF, with no re-encode. Gate it behind a tenant flag. Confirm with the owner. | M3 |
| D11 | **OpenAPI tool.** The spec says to pick rswag or committee. | Tooling. | rswag (the D-CUBBY DAM project already uses it). | M0 |
| D12 | Open items the spec itself lists: originals retention policy, Chromecast scope, burst-worker cloud. | The spec says to raise them before M8. | Not blocking M0–M7. | M8 |
| D13 | **Output bucket** ("confirm in the build"). | Credentials and domain. | A dedicated R2 bucket in IGLESIUM's account, a bucket-scoped token, and the `video-engine/` prefix. | M5 |

---

## 2. Target repository layout

```
api/                    Rails 8 API-only app (Postgres, Solid Queue, rswag, Rack::Attack, Lograge)
  app/controllers/v1/             native API
  app/controllers/stream_compat/  /compat facade
  app/controllers/internal/v1/    worker protocol
  app/controllers/admin/v1/       off unless ADMIN_API_ENABLED
  app/jobs/                       webhook delivery, finalize, sweepers, scaler
  app/services/                   probe/plan builder, master playlist writer, tokens,
                                  ssrf guard, webhooks, stream_compat mappers, storage
  lib/tasks/engine.rake           tenant / api_key / worker / signing_key tasks
  config/deploy.yml               Kamal (web, control)
  Dockerfile
worker/
  bin/worker-agent
  lib/worker/                     client (claim/heartbeat/complete/fail), runner, scratch
  lib/stages/                     fetch, probe, encode, publish, assets, audio, transcribe
  lib/transcribers/               whisper_cpp, mlx (benchmark), hosted
  launchd/                        plist + install script (dedicated user, pinned release)
  config/deploy.yml               Kamal (worker role, see D9)
  Dockerfile                      Linux image: pinned static ffmpeg, whisper.cpp CPU
edge/                   Cloudflare Worker (HMAC + RS256 JWT, Stream-style routes, CORS) + wrangler.toml
infra/                  R2 bucket, CORS, lifecycle, DNS (wrangler config or Terraform)
fixtures/               small media (generated by script where possible) + checksums
scripts/                setup, garage-bootstrap, fixture generation, benchmarks
docs/                   openapi.json, stream-inventory.md, benchmarks/, decisions/, runbooks/
docker-compose.yml      api, jobs, postgres, cloudflared; profile dev/ci adds garage + linux worker
.github/workflows/      ci.yml (api, worker, edge, pipeline-on-garage), r2-contract.yml (manual/nightly)
```

---

## 3. Milestones

Each milestone is a thin vertical slice that ends in a demonstrable state. Milestones that need the Mac Studio (M2 and the M4 benchmark) are marked **[Mac]**. They cannot be completed in CI or in a cloud container.

### M0: Foundations

**Build**
- A Rails 8 API app in `api/`. Pin Ruby in `.ruby-version` and Rails in `Gemfile.lock`. Postgres and Solid Queue (`bin/jobs`).
- Migrations for the full data model from the spec: `tenants`, `api_keys`, `videos`, `processing_runs`, `work_items`, `stage_runs`, `workers`, `renditions`, `artifacts`, `signing_keys`, `webhook_endpoints`, `webhook_deliveries`, `usage_events`. Every customer table carries `tenant_id`. Public ids are prefixed random strings (`vid_`, `run_`, `evt_`, `ten_`). `compat_uid` is 32 hex characters. Add an index on `work_items (status, available_at)`.
- Status enums and transitions as an explicit state machine (for example a small `VideoStatus` module with an allowed-transitions table), so an illegal transition raises.
- Auth: Bearer API keys (stored as prefix plus digest, with `native`/`compat` scopes) and worker tokens (which reach only `/internal/v1`). One shared error shape. A cursor pagination helper. `Idempotency-Key` storage (24 h).
- `GET /healthz` and `GET /readyz` (readiness checks the DB).
- Rake tasks: `engine:tenant:create`, `engine:api_key:create`/`revoke`, `engine:worker:create`, and `engine:signing_key:rotate` (a stub until M5/M7). Seed a tenant from `BOOTSTRAP_TENANT_NAME`. The seed prints no secrets.
- `docker-compose.yml`: api, jobs, postgres, cloudflared, plus a `dev`/`ci` profile with Garage. `scripts/garage-bootstrap.sh` sets up the single-node layout, the bucket and the keys.
- Storage adapter (`aws-sdk-s3`) with an endpoint, bucket and prefix from env, and explicit `Content-Type`/`Cache-Control` on every put.
- CI: RSpec, RuboCop, and the Garage service. rswag generates `docs/openapi.json`, CI fails if the committed copy is stale, and the API serves it at `/v1/openapi.json`.
- Lograge JSON logs with presigned query strings redacted.

**Exit:** `docker compose --profile dev up` boots. A CLI-created key authenticates. Health endpoints pass. CI is green.

### M1: One rung end to end (software, Linux worker)

**Build**
- `POST /v1/videos` (validation, tenant-default feature merge, `external_ref` dedupe, returns `202`), `GET /v1/videos/:id`, `GET /v1/videos`, `PATCH` (replace `source_url`, metadata, visibility).
- A plan builder service: probe JSON → normalized media info → ladder (`max_height`, `first_rung`, only rungs ≤ source height, one rung at native height when the source is under 360 px) → per-rung args, plus normalization flags (VFR→CFR at 24/25/30 capped at 30, `yadif` only when interlaced, rotation, an HDR→SDR tone-map flag, a has-audio / audio-only flag).
- Work item graph per run: `fetch → probe → encode(rung) → publish(rung)`, with later stages released as dependencies complete.
- Worker protocol under `/internal/v1`: `claim` (25 s long poll, `FOR UPDATE SKIP LOCKED`, `requires` matched against the capabilities the worker sends, priority first-rung > other rungs > assets, then oldest first, with backfill items lowest), `heartbeat` (120 s lease, progress), `complete` (`409` on an expired or stolen lease), `fail` (retryable or not), and `workers/ping`. A sweeper job requeues expired leases with `attempts + 1` and fails the item once the stage's retry budget is spent.
- Worker agent (Ruby): claim loop, per-item scratch dir removed in `ensure`, heartbeat thread, and these stages:
  - `fetch`: https only, streamed, Range resume, size cap enforced while streaming, free-disk ≥ 3× size check.
  - `probe`: ffprobe as an argument array.
  - `encode`: software x264, a single rung, CMAF HLS with 6 s segments. Parse `-progress pipe:1`. An uploader thread pushes `seg_*.m4s` as each one closes.
  - `publish`: rung `index.m3u8` uploaded only after all its segments, with `#EXT-X-ENDLIST`.
- Deterministic output paths `{prefix}{tenant}/{video}/{run}/hls/...`. Every stage checks the stage row plus a `HEAD` and skips work that is already done.
- Linux worker Dockerfile: pinned static ffmpeg verified by checksum, read-only root, tmpfs scratch, dropped capabilities.
- Fixture generation script (`scripts/make-fixtures.sh`) built with the pinned ffmpeg: 1080p H.264, VFR, rotated, interlaced, no-audio, audio-only, corrupt, and long-silence. HDR is sourced separately (see risks).

**Tests:** plan builder units (every fixture's probe JSON → expected plan), protocol request specs (claim, lease expiry, reclaim, duplicate complete, crashed worker), and a pipeline spec: a short fixture end to end on Garage, checking that the playlist plays in ffprobe and that segment count and headers are right.

**Exit:** a video created over the API ends with a playable single-rung HLS on Garage, encoded by the containerized worker.

### M2: Mac worker and hardware encode **[Mac]**

**Build**
- `worker/launchd/`: a plist (`KeepAlive`, log rotation), an install script that creates a dedicated low-privilege user and installs a pinned release, `pmset` guidance for keeping the machine awake, and a firewall note (outbound to the engine API and R2 only).
- ffmpeg pinned with VideoToolbox, verified by checksum. Capability detection: `videotoolbox`, `metal_whisper`, cores and free disk.
- VideoToolbox encode path: `-allow_sw 0`, `-hwaccel videotoolbox` when the probe codec is supported, the spec's bitrate table, `-force_key_frames` every 6 s. **Verify that VideoToolbox honors forced keyframes in the pinned build** by checking that segment boundaries line up across rungs.
- Benchmark harness (`scripts/bench/`) that records results to `docs/benchmarks/`: encode speed ratio per rung, concurrent hardware encodes until throughput plateaus, and VMAF of VideoToolbox against x264 on sermon fixtures. Set a VMAF floor per rung. Rungs that miss the floor get more bitrate or fall back to x264.
- Make the per-worker concurrency setting configurable and set it from the benchmark.

**Exit:** benchmark doc committed. Mac agent processes items from the same queue as the Linux worker.

### M3: Full ladder and progressive publishing

**Build**
- Fast lane: the first rung is encoded first. Its publish writes a master that lists only that rung and moves the video to `playable` (`playable_at`, `run.first_playable_at`). Remaining rungs run in parallel up to the concurrency setting. Each publish rebuilds the master. The last one moves the video to `ready`.
- Master playlist writer: `BANDWIDTH` from peak segment bitrate, `AVERAGE-BANDWIDTH`, `RESOLUTION`, `FRAME-RATE` and `CODECS` all read from the encoded output, plus `#EXT-X-INDEPENDENT-SEGMENTS`. `max-age=30` until ready, then re-upload with `max-age=300`.
- Remux fast path (see D10).
- Normalization completed: two-pass `loudnorm` (configurable), HDR tone-map with a clear rejection if the pinned ffmpeg can't do it, an audio-only HLS rendition with `kind: audio`, and no-audio handling with `has_audio: false`.
- `assets` stage: poster, thumbnails, sprite sheet, and a sprite WebVTT index.
- `finalize` control job: status, usage events, and scratch cleanup signal.
- Per-video timeline (stage runs with durations) in `GET /v1/videos/:id`.

**Tests:** playlist writer units, a pipeline spec asserting the progressive master (one rung, then all), aligned segment boundaries across rungs, and a manual playback check in hls.js plus Safari on macOS and iOS. The checklist lives in `docs/runbooks/playback-check.md`.

**Exit:** acceptance criteria 2 and 3.

### M4: Audio and transcription

**Build**
- `audio` stage, released right after the probe: 16 kHz mono PCM into scratch, plus `audio.m4a` when requested (see D7).
- `Transcriber` interface `call(audio_path, language:, prompt:)` → normalized transcript. Adapters:
  - `WhisperCpp` with Metal on the Mac (a large-v3-turbo class model, Core ML encoder optional) and on CPU in Linux with a smaller or quantized model.
  - `Hosted` (configured by env), used as a fallback on failure or timeout.
  - An MLX Whisper adapter for benchmarking only, unless it wins.
- **Verify every whisper.cpp flag** against the pinned version. Turn on VAD if supported, keep no-speech thresholds, and post-check for runs of identical segments (flag or retry).
- `transcript.json` schema v1 (with a JSON Schema file in `docs/`), `words` only when `word_timestamps: true`, and a VTT writer (≤ 2 lines of about 42 chars, 1–7 s cues, no overlap, `HH:MM:SS.mmm`).
- Transcription status lives on the run. A failure emits `video.transcript.failed` and never touches video status.
- Benchmark **[Mac]**: a 45-minute sermon, alone and while encoding. Record it in `docs/benchmarks/`. If it misses "minutes after audio", change the model or runtime before building further.

**Tests:** VTT writer units (splitting, no overlap), schema validation of the output, the silence fixture (no looping), and a check that transcription failure leaves `ready` intact.

**Exit:** acceptance criterion 4.

### M5: Delivery and tokens

**Build**
- `infra/`: R2 bucket, CORS (`GET`/`HEAD` with `Range` from IGLESIUM origins), a lifecycle rule that aborts multipart uploads after 7 days, the custom playback domain and DNS. Everything is declared in the repo.
- Index objects `index/{video_id}.json` and `index/uid/{compat_uid}.json`, written when a run becomes playable and rewritten on visibility change, reprocess and delete.
- Native tokens: a URL-safe HMAC over `video_id`, `run_id` and `exp`, with two active secrets for rotation and a 6 h default TTL. Endpoints `POST /v1/videos/:id/playback_tokens`, `GET /v1/videos/:id/playback` and `GET /v1/videos/:id/artifacts/:kind` (short-lived presigned GET).
- `edge/` Worker: `/t/{token}/{tenant}/{video}/{run}/...` verifies, then reads through the R2 binding, caching by path without the token. Signed videos are never reachable through the public path (the public route checks the index's `visibility`). CORS. Unit tests with Miniflare/Vitest.
- Cache headers per the spec's table, asserted in the pipeline spec.

**Exit:** acceptance criterion 5. Contract suite (`r2-contract.yml`) against the R2 staging bucket passes for multipart upload, headers, CORS and presign.

### M6: Webhooks and hardening

**Build**
- `webhook_endpoints` CRUD with secret rotation (two active secrets, each producing a `v1`). A delivery job that signs `Engine-Signature: t=..,v1=..`, treats `2xx` within 10 s as success, retries at 1m/5m/30m/2h/6h/24h, never follows redirects, applies the SSRF check to the target, and logs the response code plus the first 1 KB.
- Events: `video.playable`, `video.ready`, `video.failed`, `video.transcript.ready`/`failed` (with the D6 extras), and `video.deleted`. Ordered per video where possible.
- SSRF guard shared by fetch and webhooks: https only, resolve DNS, reject private, loopback, link-local, CGNAT and metadata ranges for IPv4 and IPv6, connect to the resolved IP (a pinned-IP HTTP client), and either no redirects or re-check every hop. The worker fetch uses the same rules, implemented in the worker library.
- Limits (20 GB, 6 h, configurable) and stable error codes. `source_expired` followed by a `PATCH` resumes the run.
- `POST /v1/videos/:id/reprocess` (new run prefix, old URLs stay valid) and `DELETE` (removes the prefix and index objects, then marks the video `deleted`). Sweepers: superseded run prefixes after 7 days, scratch, and deleted tombstones.
- Rack::Attack rate limits by key and by IP. Security events logged.

**Tests:** SSRF suite (private addresses, IPv6, DNS rebinding, redirects), webhook signing and retry units, reprocess and delete pipeline specs, and the worker-kill test (acceptance 6).

**Exit:** acceptance criteria 6 and 8.

### M7: Stream-compatible API

The inventory is already done. `docs/stream-inventory.md` is committed. Build exactly what it lists, as thin adapters over the `/v1` services:

| Endpoint | Notes |
| --- | --- |
| `POST /compat/accounts/:account_id/stream/copy` | `url`, `requireSignedURLs`, `meta.name` → create video. Returns the Stream video object. |
| `GET /compat/accounts/:account_id/stream/:uid` | Stream video object (`uid`, `readyToStream`, `status.state`/`pctComplete`/`errorReasonCode`/`errorReasonText`, `duration`, `meta.duration`, `input.width/height`, `thumbnail`, `playback.hls`, `requireSignedURLs`, `meta`, `created`, `modified`). |
| `DELETE /compat/accounts/:account_id/stream/:uid` | Delete. |
| `POST /compat/accounts/:account_id/stream/:uid/token` | `exp` → engine-minted RS256 JWT. |
| Upload endpoints (`POST /stream`, tus, `direct_upload`) | Only if D1 goes that way. |
| GraphQL usage shim | Only if D5 goes that way. |
| `/stream` list, `/stream/keys`, `/stream/webhook` | **Not built** (not used). Keys and the webhook URL are handled by the admin CLI (`engine:signing_key:rotate`, `engine:compat_webhook:set`). |

- Envelope `{result, success, errors, messages}`. The quota error maps to code `10011`/HTTP 413 only if the engine ever imposes a quota (it does not in v1). Status mapping per the spec. Note that the app also understands `pendingupload`, `pending`, `downloading` and `processing`.
- Signing keys: generate an RSA keypair, return the private key once, store the public JWK, and publish `keys/{kid}.json`. The edge Worker verifies RS256 (`kid`, `sub` = uid, `exp`, `nbf`) for `/{uid-or-token}/manifest/video.m3u8` and `/thumbnails/thumbnail.jpg` (D4). IGLESIUM keeps minting tokens locally with its existing key, so the engine must accept a public key **imported** through the CLI (`engine:signing_key:import KID=.. JWK=..`), not only keys it generated itself.
- Stream-format webhook on its own endpoint record: `Webhook-Signature: time=..,sig1=..` (see D2), sent on ready and error.
- Contract tests: Cloudflare's Ruby SDK or raw HTTP pointed at `/compat`, using recorded Stream fixtures for each call in the inventory. Also replay the IGLESIUM webhook verifier logic against the engine's signed output.

**Exit:** acceptance criterion 7. A written cutover checklist for IGLESIUM covering D1, D3, CSP and env vars (`docs/runbooks/iglesium-cutover.md`).

### M8: Production

- Kamal configs (D9). Managed Postgres. Secrets in the Kamal secrets file only. Migrations stay backward compatible. A long `stop_wait_time` on the worker role, plus lease release on SIGTERM.
- Nightly Postgres backup to the output bucket under a separate prefix, with a restore test run before launch.
- Metrics and alerts per the spec: no worker for 5 min, queue age, lease expiries, disk < 20 %, R2 and webhook error spikes. Prometheus-style endpoint or log-based, decided in M8.
- Runbooks: Mac recovery (single point of failure), key rotation, signing key rotation, and stuck-queue handling.
- `Provisioner` interface (`scale_up(n)`, `scale_down`, cooldown, max) with one adapter (Hetzner Cloud by default, see D12).
- Raise the D12 questions with the owner.

**Exit:** acceptance criteria 1 (final benchmark) and 9 (the same pipeline suite on Garage and R2 staging).

---

## 4. Cross-cutting working agreements

- **Verify, don't recall:** check ffmpeg, whisper.cpp, R2, Garage, Kamal and Stream API behavior against the pinned versions and current docs. Record findings in `docs/decisions/NNNN-*.md`.
- Pin everything (Ruby, gems, Node for the edge Worker, ffmpeg and whisper.cpp builds with checksums, the Garage image tag) in lockfiles plus `scripts/setup.sh`.
- Run every external tool through an argument array with `-protocol_whitelist file`. Never run it through a shell.
- Logs carry `video_id`, `run_id`, `work_item_id`, `worker` and `stage` on every line.
- Keep `docs/openapi.json`, `docs/stream-inventory.md` and `docs/benchmarks/` current as part of each milestone's definition of done.

## 5. Main risks

| Risk | Mitigation |
| --- | --- |
| VideoToolbox ignores forced keyframes or misaligns segments across rungs | Verify in M2. Fall back to x264 for affected rungs, or use fixed-GOP flags if the build supports them. |
| VideoToolbox quality below x264 at the spec bitrates | VMAF floor per rung, set in M2. Raise the bitrate or use x264 for that rung. |
| Garage's S3 gaps hide R2 behavior | R2 staging contract suite from M5 onward. Pipeline suite runs on both before release. |
| Whisper looping or slowness when sharing the chip with encodes | Benchmark under load in M4. VAD, the repeat check, and the hosted fallback. |
| The "change only the base URL" premise fails (D1, D3) | Settle D1 and D3 early. Ship a cutover checklist for app-side changes. |
| HDR fixture licensing and size | Record a short iPhone HLG clip. Keep it under a few MB, or store it in a fixture bucket and fetch it in CI. |
| Mac Studio is a single point of failure | Accepted for the MVP. Recovery runbook. A Linux worker can drain the queue in software mode. |

## 6. Immediate next steps

1. The owner confirms or overrides D1, D2, D3, D6 and D10. The rest can proceed on the defaults.
2. Start M0 in this repository on the working branch.
3. Have the Mac Studio available for M2. M1 can run entirely in containers and CI in the meantime.
