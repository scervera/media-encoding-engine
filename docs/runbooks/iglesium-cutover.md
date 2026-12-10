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

Run these on your own machine, from `api/` in this repo. `bin/kamal rake` runs each task in
the engine's web container on the production server ([production.md](production.md)).
Replace each `<...>` with the value it names.

```sh
cd api

# The account id the app already sends, CLOUDFLARE_STREAMING_ACCOUNT_ID.
bin/kamal rake engine:tenant:compat_account TENANT=iglesium COMPAT_ACCOUNT_ID=<account id>

# Prints the API key once: it goes in CLOUDFLARE_STREAMING_API_TOKEN.
bin/kamal rake engine:api_key:create TENANT=iglesium LABEL=iglesium-prod SCOPES=native,compat

# <app> is IGLESIUM's own host. Prints the signing secret once:
# it goes in CLOUDFLARE_STREAM_WEBHOOK_SECRET.
bin/kamal rake engine:compat_webhook:set TENANT=iglesium \
  URL=https://<app>/api/v1/integrations/cloudflare/stream_webhooks
```

The app signs its own playback links, so the engine needs the public half of its key. That
key was created once through Cloudflare (`POST /stream/keys`), and the app holds it in its
production settings:

- `CLOUDFLARE_STREAMING_SIGNING_KEY_ID`: the key id, for `KID=`.
- `CLOUDFLARE_STREAMING_SIGNING_KEY_PEM` or `CLOUDFLARE_STREAMING_SIGNING_KEY_JWK`: the
  private key. Paste the value as it is: the import takes PEM, JWK, or either one in base64.

`engine:signing_key:import` reads the key from standard input, which `bin/kamal rake` does
not pass on, so send it over SSH. Copy the private key's value to the clipboard, then:

```sh
pbpaste | ssh root@107.6.54.18 'docker exec -i $(docker ps -q --filter label=service=media-engine-api --filter label=role=web | head -1) \
  bin/rails engine:signing_key:import TENANT=iglesium KID=<CLOUDFLARE_STREAMING_SIGNING_KEY_ID>'
```

It prints `Imported the public half of ...`. The engine keeps only the public half, and the
private key is never written to a file. Clear the clipboard afterwards. If the command finds
no container, get the web container's name from `ssh root@107.6.54.18 docker ps` and use it
in place of `$(...)`.

In the app:

| Setting | Value |
| --- | --- |
| Stream API base URL | `https://engine.iglesium.com/compat` instead of `https://api.cloudflare.com/client/v4` |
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
