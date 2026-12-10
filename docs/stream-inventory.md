# Stream inventory: Cloudflare Stream calls and fields used by IGLESIUM

Source: IGLESIUM codebase as of 2026-12-04. Only code reachable from `apps/api/app`, `lib` and `config` counts as "in use".

## Auth and base URL

- REST base: `https://api.cloudflare.com/client/v4/accounts/{CLOUDFLARE_STREAMING_ACCOUNT_ID}`
- Header: `Authorization: Bearer {CLOUDFLARE_STREAMING_API_TOKEN}`
- Main client: `apps/api/app/services/cloudflare_streaming_service.rb`
- Every call reads the envelope: `success`, `errors[].code`, `errors[].message`, `messages[]`.
- Error code `10011` or HTTP 413 means "account quota reached" (`StreamAccountLimitError`), not "file too large".

## REST calls in use

| # | Call | Fields sent | Fields read back | Callers |
| --- | --- | --- | --- | --- |
| 1 | `POST /stream` (multipart) | `file` | `result.uid`, `result.playback.hls`, `result.thumbnail`; logged only: `status.state`, `status.pctComplete`, `readyToStream`, `meta.duration` | `CloudflareStreamingUploadJob` |
| 2 | `POST /stream/copy` | `url`, `requireSignedURLs`, `meta.name` | `uid`, `playback.hls`, `thumbnail`, `status.state` | `CloudflareStreamingUploadJob` |
| 3 | `POST /stream?direct_user=true` (tus create) | headers `Tus-Resumable: 1.0.0`, `Upload-Length`, `Upload-Metadata` (`name`, `maxDurationSeconds`, `requiresignedurls`) | response headers `Location` (upload URL), `stream-media-id` (uid) | direct uploads with a known size; `upload_video_via_tus_direct_creator` |
| 4 | `PATCH {tus Location}` | headers `Tus-Resumable`, `Upload-Offset`; 50 MiB chunks | `Upload-Offset` header | tus upload path |
| 5 | `POST /stream/direct_upload` | `maxDurationSeconds`, `requireSignedURLs` | `result.uploadURL`, `result.uid` | `VideoAssetsController`, `Cloudflare::CreateDirectUpload` (no-size fallback) |
| 6 | `GET /stream/{uid}` | none | `status.state`, `status.pctComplete`, `readyToStream`, `playback.hls`, `thumbnail`, `meta.duration` | `Cloudflare::SyncStreamStatus` (polling fallback), `SyncStreamVideoMetadataJob` |
| 7 | `POST /stream/{uid}/token` | `exp` | `result.token`, `errors[].code` / `message` | `Cloudflare::CreatePlaybackToken`, only when no signing key is configured |
| 8 | `DELETE /stream/{uid}` | none | `success`, `errors` | `VideoAssetsController`, `Cloudflare::PurgeStreamUid`, `Cloudflare::StreamOrphanRetryJob` |
| 9 | `POST /client/v4/graphql` | query `streamMinutesViewedAdaptiveGroups`, filter `accountTag`, `date_geq`, `date_lt` | `sum.minutesViewed`, `dimensions.uid` | `Cloudflare::StreamAnalyticsClient` (delivered-minutes usage sync) |

Status states the app handles: `pendingupload`, `pending`, `queued`, `downloading`, `inprogress`, `processing`, `ready`, `error`.

Note: `CloudflareStreamingUploadJob` copies the whole Stream `result` object into the media source's `metadata`. More fields are stored than the table lists, but only the listed ones are read.

## Signed playback tokens without an API call

`Cloudflare::StreamSigningKey` mints the token locally as an RS256 JWT:

- Claims: `sub` = uid, `kid`, `exp`. Header: `kid`, `alg: RS256`.
- Env: `CLOUDFLARE_STREAMING_SIGNING_KEY_ID` plus `..._PEM` or `..._JWK` (raw or base64).
- When these are set, call #7 is never made. The signing key itself was created once by hand (`POST /stream/keys`); the app never calls `/stream/keys`.

## Incoming webhook

- Endpoint: `POST /api/v1/integrations/cloudflare/stream_webhooks`
- Signature check, only when `CLOUDFLARE_STREAM_WEBHOOK_SECRET` is set:
  - Header `Webhook-Signature: time=…,sig1=…`
  - `sig1` = HMAC-SHA256 hex of `{raw body}.{time}`
  - Accepts timestamps from 5 minutes old to 60 seconds ahead.
- Payload fields read: `uid`, `status.state`, `status.errorReasonText`, `status.errorReasonCode`, `duration` (fallback `meta.duration`), `thumbnail`.
- The webhook URL was registered by hand; the app never calls `/stream/webhook`.

## Delivery URL shapes

| URL | Built in | Purpose |
| --- | --- | --- |
| `https://customer-{account_id}.cloudflarestream.com/{uid}/manifest/video.m3u8` | upload job, webhook handler, `SyncStreamStatus` | HLS URL stored on the media source |
| `https://videodelivery.net/{token}/manifest/video.m3u8` | `Video::Providers::CloudflareStreamProvider` | signed playback session |
| `https://videodelivery.net/{token}/thumbnails/thumbnail.jpg?time={t}s&height=720` | `media_catalog_poster_frame_cloudflare_fallback.rb` | poster frame capture |

Frontend (`apps/web`):

- Detects Stream URLs by host substring `cloudflarestream.com` or `videodelivery.net`.
- The CSP allows `*.cloudflarestream.com` and `*.videodelivery.net`.
- `CloudflareStreamPlayer.tsx` builds `https://iframe.videodelivery.net/{id}` with `autoplay`, `controls`, `muted`, `loop`, `poster`, but no file imports it. The engine does not need an iframe player.

## Defined in the client but never called

No callers outside `cloudflare_streaming_service.rb`, so the engine does not need them:

- Captions: `POST /stream/{uid}/captions/{lang}/generate`, `GET /stream/{uid}/captions`, `GET /stream/{uid}/captions/{lang}/vtt`.
  Later called by the media catalog's `StreamCaptionTranscription`, so the engine now has all
  three (`StreamCompat::Captions`).
- Audio download: `POST /stream/{uid}/downloads/audio`, `GET /stream/{uid}/downloads`
- Extra audio tracks: `POST /stream/{uid}/audio/copy`, `GET /stream/{uid}/audio`, `DELETE /stream/{uid}/audio/{audio_uid}`

Several specs test service classes that no longer exist in `app/`, so they look stale: `curriculum/lesson_audio/stream_dub_audio_*`, `media_catalog/audio_canonical_extractor`, `enterprise_learner_api/hls_audio_tracks_builder`.

## Differences from the build spec's "likely subset"

| Likely subset entry | Inventory finding |
| --- | --- |
| `POST /stream/copy`, `GET /stream/{uid}`, `DELETE /stream/{uid}`, `POST /stream/{uid}/token` | In use. Keep. |
| `GET /stream` (list) | Not used. Drop. |
| `POST, GET, DELETE /stream/keys` | Not called by the app (key made by hand). Optional: admin CLI instead. |
| `PUT, GET, DELETE /stream/webhook` | Not called by the app (URL set by hand). Optional: admin CLI instead. |
| Not in the list | Add: `POST /stream` multipart, tus `POST /stream?direct_user=true` + `PATCH`, `POST /stream/direct_upload`, GraphQL `streamMinutesViewedAdaptiveGroups` (or an equivalent usage endpoint), and the three delivery URL shapes. |
