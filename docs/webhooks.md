# Receiving webhooks

Create an endpoint with `POST /v1/webhook_endpoints` and keep the `secret` from the answer.
It is shown once. The URL must be https and reachable from the internet.

```json
{
  "id": "evt_7d2k9xw3m1qa8c5z",
  "type": "video.ready",
  "created_at": "2026-12-04T15:12:41Z",
  "tenant_id": "ten_1",
  "data": { "video_id": "vid_9f3k2", "external_ref": "sermon_8841", "run_id": "run_4m1x", "status": "ready" }
}
```

| Type | Sent when | Also in `data` |
| --- | --- | --- |
| `video.playable` | The first quality can be played | |
| `video.ready` | Every quality is there | |
| `video.failed` | Processing failed for good. After a reprocess, the old version still plays | `error_code` |
| `video.transcript.ready` | The transcript and captions exist | `language`, `model`, `duration_seconds` |
| `video.transcript.failed` | There will be no transcript; the video is unaffected | `error_code` |
| `video.deleted` | The video's files are gone | |

## Rules

- Answer with any 2xx within 10 seconds. Redirects count as failures.
- Failed deliveries are tried again after 1 minute, 5 minutes, 30 minutes, 2, 6 and 24 hours.
- **An event can arrive twice, or out of order.** Skip an `id` you have handled, and fetch
  `GET /v1/videos/:id` for the current state.

## Check the signature

`Engine-Signature: t=<unix time>,v1=<hex>` signs the time, a dot and the raw body with your
secret (HMAC-SHA256). For 24 hours after `POST /v1/webhook_endpoints/:id/rotate_secret` there
are two `v1` values, one per secret.

```ruby
parts = request.headers["Engine-Signature"].split(",").map { |part| part.split("=", 2) }
time = parts.assoc("t").last
expected = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{time}.#{request.raw_post}")
valid = (Time.now.to_i - time.to_i).abs < 300 &&
  parts.any? { |name, value| name == "v1" && ActiveSupport::SecurityUtils.secure_compare(value, expected) }
```
