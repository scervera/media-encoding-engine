# Moving IGLESIUM from Cloudflare Stream to the engine

IGLESIUM's own changes are tracked in Notion: [IGLESIUM changes required for the video
engine cutover](https://app.notion.com/p/42c65ef4207e81768b67e3750a46b78b). This is the order
to do things in, and the engine's side of each.

## 1. Before anything else

- Playback is deployed on `media.iglesium.com` ([Cloudflare runbook](cloudflare.md)).
- The engine API has a public https address.
- IGLESIUM's changes are live with the Stream hosts still first in `VIDEO_PLAYBACK_HOSTS`, so
  nothing changes for viewers. That includes uploads to its own R2 bucket, the webhook
  verifier fix and the CSP.

## 2. Connect the app

```sh
# The account id the app already sends, CLOUDFLARE_STREAMING_ACCOUNT_ID.
bin/rails engine:tenant:compat_account TENANT=iglesium COMPAT_ACCOUNT_ID=...
bin/rails engine:api_key:create TENANT=iglesium LABEL=iglesium-prod SCOPES=native,compat
bin/rails engine:compat_webhook:set TENANT=iglesium \
  URL=https://<app>/api/v1/integrations/cloudflare/stream_webhooks
# The app signs its own playback links. Only the public half of its key is kept.
bin/rails engine:signing_key:import TENANT=iglesium KID=<CLOUDFLARE_STREAMING_SIGNING_KEY_ID> < key.pem
```

With Compose, run these as `docker compose exec -T api bin/rails ...`. Delete `key.pem`
afterwards.

In the app:

| Setting | Value |
| --- | --- |
| Stream API base URL | `https://<engine>/compat` instead of `https://api.cloudflare.com/client/v4` |
| `CLOUDFLARE_STREAMING_API_TOKEN` | The API key |
| `CLOUDFLARE_STREAM_WEBHOOK_SECRET` | The secret `compat_webhook:set` printed |
| `VIDEO_PLAYBACK_HOSTS` | `media.iglesium.com` first, then the Stream hosts |

Upload one video and watch it, as a member and signed out. To go back, restore the four
values. New videos then go to Stream again, and those already on the engine keep playing.

## 3. Move the old videos

Create each one again from its original file with `POST /stream/copy`, then save its new
`uid`. Do not copy from Stream, which would lose quality. When none are left there, remove
the Stream hosts from `VIDEO_PLAYBACK_HOSTS`.

## What differs from Stream

- No uploads, captions, downloads, iframe player, DASH, or list of videos. The app uses none
  of them once its uploads go to R2.
- Links limited by country or address (`accessRules`) are refused.
- Viewing minutes come from `GET /v1/usage?group_by=video`, which also gives each `uid`.
- `readyToStream` is true while a video is processed again, because the old version plays.
