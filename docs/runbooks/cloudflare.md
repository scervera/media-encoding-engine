# Cloudflare setup for playback

All playback goes through the edge Worker in [`edge/`](../../edge/), on
`media.iglesium.com`. It runs in IGLESIUM's Cloudflare account, next to the output bucket.

Done on 2026-12-05 in account `7c4a5bfec757cac2b030075041954de9`, with wrangler 4.165:
the two buckets, the three tokens (kept in the password manager), the deploy and both
secrets. See [Status](#status) for what is still open.

## Once

You need Node 24, `npm ci` in `edge/`, and `npx wrangler login` with access to the account.
`iglesium.com` must be a zone in it, with no DNS record for `media` yet.

```sh
cd edge
npx wrangler r2 bucket create iglesium-video-engine
npx wrangler r2 bucket create iglesium-video-engine-staging
npx wrangler r2 bucket lifecycle list iglesium-video-engine   # aborts uploads after 7 days by default
```

Turn on Analytics Engine: **Storage & databases → Analytics Engine**. Without it the deploy
fails with code 10089.

In the dashboard, create these tokens:

| Token | Permission | Where it goes |
| --- | --- | --- |
| R2 API token, one per bucket | Object Read & Write, that bucket only | `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` of the API and the workers |
| API token | Account Analytics: Read | `CLOUDFLARE_ANALYTICS_TOKEN` of the API, with `CLOUDFLARE_ACCOUNT_ID` |

The bucket stays private. It needs no CORS rules, because the Worker adds the headers.

## Deploy

Check two settings in `edge/wrangler.jsonc` first:

- `ENGINE_API_URL`: the API's public https address. While it is empty, only frames that
  already exist are served.
- `ALLOWED_ORIGINS`: the sites whose pages play videos. Keep `https://www.gstatic.com`, which
  is Google Cast's receiver. IGLESIUM can also serve customers on their own domains
  (Cloudflare for SaaS). Those sites cannot play videos until their domain is listed here,
  or the list is `*`, which allows every site. Private videos need a token either way.

```sh
npm test
npx wrangler deploy                              # also creates the DNS record and certificate
npx wrangler secret put PLAYBACK_TOKEN_SECRETS   # same value as the API's
npx wrangler secret put EDGE_SECRET              # same value as the API's
```

## Replace the token secret

`PLAYBACK_TOKEN_SECRETS` is a comma-separated list. The API signs with the first, and the
Worker accepts all of them.

1. Give the Worker `new,old`.
2. Give the API `new,old` and restart it.
3. A day later (the longest token lifetime), give both `new`.

## After the first deploy

- Run the pipeline test against the staging bucket.
- Play a signed video on a Chromecast with the Default Media Receiver: seeking, quality
  changes and a caption track.
- Watch a video, wait a few minutes, and check `GET /v1/usage`.

## Status

- **Viewing data is off.** On 2026-12-05 the deploy kept failing with "You need to enable
  Analytics Engine" (code 10089), even after it was turned on in the dashboard. The
  `analytics_engine_datasets` line in `edge/wrangler.jsonc` is commented out, and the Worker
  runs without it, so views are not counted. To restore it, uncomment the line and run
  `npx wrangler deploy`. If 10089 comes back, check the account's Workers plan.
- **Checked live:** the certificate is valid; an unknown video returns 404 with or without a
  token; a forged Stream-style token returns 403; CORS answers iglesium.com and not other
  sites. A real private video being refused without a token, and played with one, is
  checked once the staging pipeline test runs against R2 (M8).
