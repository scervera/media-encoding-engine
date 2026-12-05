# 0012. Production: hosting, backups, alerts and burst workers

**Status:** accepted, M8. The Cloudflare Containers adapter waits for its spike.

## Decision

- **One small server runs the API.** The owner's own Ubuntu 24.04 server (2 vCPU, 2 GB) runs
  the web role, the control role (Solid Queue) and Postgres as a Kamal accessory, not a
  managed database. Encoding never happens there. It is sized for that: one Puma process
  with 3 threads, one Solid Queue process per queue group, Postgres with 128 MB of shared
  buffers, and a 2 GB swap file as a safety net.
- **Cloudflare sits in front of the API.** `engine.iglesium.com` is proxied. kamal-proxy
  serves a Cloudflare Origin CA certificate, so only Cloudflare can complete TLS to it.
  The API trusts Cloudflare's published address ranges when it reads `X-Forwarded-For`.
  Without that, every client would look like a Cloudflare edge, and the failed-login ban
  would block a whole edge.
- **Images go through Kamal's local registry**, pushed over SSH, so no registry account is
  needed. Builds run from the working tree (the API image includes `docs/openapi.json`
  from the repository root), and a pre-build hook refuses uncommitted or unpushed changes.
- **Backups go to their own bucket.** pg_dump runs nightly and streams into
  `iglesium-video-engine-backups`, under a token that only the API holds. The video
  bucket's token also goes to every encoding worker, burst workers included, and a dump
  holds webhook secrets and every record. The code refuses to back up into the output
  bucket. Dumps are kept for 30 days. Each week the newest is restored into a scratch
  database to prove it loads.
- **Alerts are email from the engine itself.** Every 5 minutes a job logs the spec's
  metrics as one JSON line (`ops.metrics`) and checks for these conditions:
  - a worker silent for 5 minutes
  - work waiting 30 minutes
  - 3 or more lease expiries in an hour
  - scratch disk below 20 percent
  - 3 or more upload failures in an hour
  - 10 or more failing webhooks
  - no backup in 26 hours
  - no passing restore test in 8 days

  Each condition emails once when it starts, again every 6 hours while it lasts, and
  once when it clears. The address comes from `ALERT_EMAIL`, sent over SMTP. Without
  either, alerts are only logged. There is no external monitoring service. If the
  server itself goes down, nothing on it can send an email. That gap is accepted for
  now; see Consequences.
- **A stopping worker hands its items back.** On SIGTERM the agent reports
  `worker_shutdown`, and the item is offered again at once, without using an attempt.
  Deploys, restarts and scale-downs therefore cost no retries, and Kamal's `drain_timeout`
  can be short (60 s).
- **Work routes by scratch disk.** Once the source size is known, every item that reads
  the source needs three times that free. A worker only gets items that fit what it
  reports. A fetch that fails with `disk_pressure` raises its own requirement above that
  worker's free space, without using an attempt, so a larger worker (the Mac) takes it.
  This is how a 20 GB burst worker leaves large sermons to the Mac.
- **Burst workers.** `Burst::Provisioner` has adapters with `running` and `scale_to(n)`.
  `Burst::Scaler` runs every minute:
  - It counts work a burst worker could take: fetch, encode, assets and audio items that
    need no Mac capability and fit 16 GB of scratch.
  - Once that work has waited 5 minutes, it aims for one worker per 2 items, up to
    `BURST_MAX`, at most one change every 3 minutes.
  - It scales to zero when nothing is waiting and no burst worker holds a lease.

  Transcription stays on the Mac, for its larger model. The first adapter talks to a
  launcher Worker that owns Cloudflare Containers. It is off (`BURST_MAX=0`) until the
  spike records run-time limits, eviction behaviour and real x264 speed.

## Consequences

- The server is a single point of failure for the API, as the Mac is for encoding.
  Backups make it rebuildable: docs/runbooks/operations.md, "Rebuild the API server".
- An outage of the server or its mail path sends no alert. An external uptime check on
  `https://engine.iglesium.com/healthz` (Cloudflare Health Checks, or any uptime service)
  would cover it and is the next step if that matters.
