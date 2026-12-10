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

Run these on your own machine, in the `api` folder of the media-encoding-engine repo.
`bin/kamal rake` runs each task in the engine's web container on the production server
([production.md](production.md)). Replace each `<...>` with the value it names.

```sh
cd api   # from the repo's top folder

# The account id the app already sends, CLOUDFLARE_STREAMING_ACCOUNT_ID.
bin/kamal rake engine:tenant:compat_account TENANT=iglesium COMPAT_ACCOUNT_ID=<account id>

# Prints the API key once: it goes in CLOUDFLARE_STREAMING_API_TOKEN.
bin/kamal rake engine:api_key:create TENANT=iglesium LABEL=iglesium-prod SCOPES=native,compat

# Transcribe every copy, so captions are ready when the app asks for them.
bin/kamal rake engine:tenant:compat_captions TENANT=iglesium LANGUAGE=auto

# <api host> is IGLESIUM's API host (api.iglesium.org), not the Next.js site. Prints the signing secret once:
# it goes in CLOUDFLARE_STREAM_WEBHOOK_SECRET.
bin/kamal rake engine:compat_webhook:set TENANT=iglesium \
  URL=https://<api host>/api/v1/integrations/cloudflare/stream_webhooks
```

The app signs its own playback links, so the engine needs the public half of its key. That
key was created once through Cloudflare (`POST /stream/keys`), and the app holds it in its
production settings:

- `CLOUDFLARE_STREAMING_SIGNING_KEY_ID`: the key id, for `KID=`.
- `CLOUDFLARE_STREAMING_SIGNING_KEY_PEM` or `CLOUDFLARE_STREAMING_SIGNING_KEY_JWK`: the
  private key, as PEM, JWK, or either one in base64. Copy the value as it is.

[`scripts/import-signing-key.sh`](../../scripts/import-signing-key.sh) imports it from the
clipboard over SSH, because `bin/kamal rake` does not pass the key on. From the repo's top
folder:

```sh
scripts/import-signing-key.sh <CLOUDFLARE_STREAMING_SIGNING_KEY_ID>
```

1. Start the script first. Copying the command after the key would replace the key on the
   clipboard.
2. When it asks, copy the private key. **Do not paste it into the terminal.** Click back in
   the terminal and press Enter.
3. It shows what kind of value the clipboard holds, never the key itself. It sends nothing
   if that isn't a key. Then it prints `Imported the public half of ...` and empties the
   clipboard.

The engine keeps only the public half, and the private key is never written to a file.

In the app's production settings. IGLESIUM's own runbook for these is
`stream-compatible-engine-endpoints.md` in its repo.

| Setting | Value |
| --- | --- |
| `CLOUDFLARE_STREAM_API_BASE_URL` | `https://engine.iglesium.com/compat` (unset means `https://api.cloudflare.com/client/v4`) |
| `CLOUDFLARE_STREAM_DELIVERY_BASE_URL` | `https://media.iglesium.com`, with no trailing slash |
| `NEXT_PUBLIC_CLOUDFLARE_STREAM_DELIVERY_BASE_URL` | `https://media.iglesium.com`, or leave it unset: `bin/kamal_deploy` copies the value above |
| `CLOUDFLARE_STREAMING_ACCOUNT_ID` | Unchanged: the id given as `COMPAT_ACCOUNT_ID` above |
| `CLOUDFLARE_STREAMING_API_TOKEN` | The API key |
| `CLOUDFLARE_STREAM_WEBHOOK_SECRET` | The secret `compat_webhook:set` printed |
| `CLOUDFLARE_STREAMING_SIGNING_KEY_*` | Unchanged: the engine checks tokens with the public half imported above |
| `VIDEO_PLAYBACK_HOSTS` | `media.iglesium.com` first, then the Stream hosts, if the app still reads it |

The app then calls `https://engine.iglesium.com/compat/accounts/<account id>/stream/...`.
Playback, thumbnail and poster links become `https://media.iglesium.com/<uid or signed
token>/manifest/video.m3u8` and `.../thumbnails/thumbnail.jpg?time=...`, which the edge
Worker serves. The `NEXT_PUBLIC_` value is built into the web app, so changing it needs a
new web build, not only a restart.

The engine has no upload endpoints: `direct_upload` and chunked (tus) uploads are not
there. New videos must go to IGLESIUM's R2 bucket and then `POST /stream/copy`. A code path
that still uploads to Stream fails once the API base URL points at the engine.

Webhooks carry `Webhook-Signature: time=<unix seconds>,sig1=<hex>`, an HMAC-SHA256 of
`<time>.<body>` as Cloudflare signs them. IGLESIUM's verifier must check that order. Until
webhooks arrive, the app still finds a ready video by checking its status while the page is
open.

Upload one video and watch it, as a member and signed out. To go back, unset the three
`*_BASE_URL` settings and restore the Stream token and webhook secret, then redeploy the web
app. New videos then go to Stream again. Videos already on the engine stop playing in the
app, because their links are built from the delivery URL: move them back before going back.

## 3. Move the old videos

Create each one again from its original file with `POST /stream/copy`, then save its new
`uid`. Do not copy from Stream, which would lose quality. When none are left there, remove
the Stream hosts from `VIDEO_PLAYBACK_HOSTS`.

## What differs from Stream

- No uploads, downloads, iframe player, DASH, or list of videos. The app uses none of them
  once its uploads go to R2.
- Captions are generated ones only (`captions/<lang>/generate`, `captions`,
  `captions/<lang>/vtt`), made by the engine's Whisper transcribe stage on the Mac. One
  language a video. With `compat_captions` set, every copy is transcribed as it is processed,
  in the language Whisper hears (`auto`). Asking for another language is refused with a
  400 whose message starts with `caption_language_mismatch:` and names both languages;
  IGLESIUM shows that message as the reason its transcription step failed. It does not fall
  back to transcribing on its own.
- Without `compat_captions`, a transcript asked for later needs the source: the worker keeps
  it 6 hours and IGLESIUM's copy URL lasts 6 hours. After that, captions end in `error`.
- A caption with `status: "error"` also carries `errorReasonCode` (`no_audio`,
  `source_expired`, `source_unreachable`, `transcribe_failed`, `stage_timeout` or `unknown`)
  and `errorReasonText`. Stream has no such fields; IGLESIUM reads them to say why its
  transcription step failed.
- Links limited by country or address (`accessRules`) are refused.
- Viewing minutes come from `GET /v1/usage?group_by=video`, which also gives each `uid`.
- `readyToStream` is true while a video is processed again, because the old version plays.
