# 0009. Playback delivery

**Status:** accepted, M5. Refines D4, D5 and D12b.

## Decision

- **Tokens sit in the path** and cover one video, one run and an expiry. Playlists use
  relative URLs, so every segment request carries the token without rewriting playlists.
  Stream-style URLs work the same way: `/{uid or JWT}/manifest/` is the folder `hls/`.
- **The Worker never asks the API who may watch.** It reads `index/{video_id}.json` from the
  bucket, cached for 30 seconds. A change of visibility is written there in the same
  transaction, and takes up to about 30 seconds to reach viewers.
- The index points at the run viewers should see, so a video stays watchable while it is
  processed again ([0010](0010-reprocess-delete-webhooks.md)).
- **Only playback files are served.** Transcripts and the audio file come from
  `GET /v1/videos/:id/artifacts/:kind`, as 15-minute links straight to storage.
- **Frames:** the API waits up to 10 seconds for a worker to make a missing frame, which took
  about 1 second in tests. If that fails the Worker answers 503, not the poster: IGLESIUM
  saves these pictures, and would keep the wrong one. A frame is cut from the one published
  segment that holds it, so the source is not needed. At most 200 per run.
- **Analytics** count delivered segments, each worth the video's average segment length. A
  player that buffers ahead and stops counts slightly too much. No viewer key is stored: the
  plan's "coarse session key" would be personal data that minutes viewed does not need.
- JWTs are checked against `keys/{kid}.json`, and a tenant's key opens only that tenant's
  videos. M7 writes those files.

## Consequences

- Bucket CORS rules are not needed. The Worker adds the headers.
- Viewing data older than three months is gone, which is Cloudflare's limit.
- Uncached frames need a running worker and an API that Cloudflare can reach.
