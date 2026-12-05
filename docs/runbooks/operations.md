# Operations

What to do when an alert email arrives, and the routine jobs: rotating secrets, rebuilding
the API server. Commands run from `api/` on the Mac you deploy from
([production.md](production.md)).

Start with `bin/kamal health`. It prints the metrics, the failing checks, and the alerts
still open. The same metrics are logged every 5 minutes as an `ops.metrics` line.

## Alerts

Each alert emails when it starts, every 6 hours while it lasts, and when it clears. The
thresholds are environment variables (`ALERT_*`, see `Ops::Checks::DEFAULTS`).

### `worker_silent:<name>`: a worker stopped checking in

Workers call the API at least every 30 seconds: idle ones to ask for work, busy ones to
keep their leases.

- **Mac:** check that it's awake and on the network. Then check the agent with
  `sudo launchctl print system/com.iglesium.media-worker` and its log, both described in
  [mac-worker.md](mac-worker.md). A crash loop shows in the log; an expired or disabled
  token shows as "engine rejected the worker".
- **Mac won't come back:** its items return to the queue when their leases expire (about
  2 minutes), and wait. Linux and burst workers take what they can. VideoToolbox-only
  work and transcription wait for the Mac. To replace the Mac, install the agent on
  another Apple silicon Mac with a new token ([mac-worker.md](mac-worker.md)), then
  disable the old one: `bin/kamal rake engine:worker:disable NAME=mac-studio`.
- **A worker you retired:** disable it, and the alert clears.

### `queue_age`: work has waited more than 30 minutes

The email lists what is waiting, by stage.

1. Is any worker alive? Check `workers` in `bin/kamal health`. If not, see
   `worker_silent`.
2. Are the workers busy? Check `leased`. A long sermon can hold the Mac's slots for a
   while. That is normal if `leased` is moving between checks.
3. Does any worker qualify? An item needs every capability in its `requires`, and
   `min_scratch_bytes` of free disk. In `bin/kamal console`:

   ```ruby
   WorkItem.claimable.order(:priority, :id).first(5).map { _1.slice(:id, :stage, :requires, :min_scratch_bytes, :last_error_code) }
   Worker.enabled.pluck(:name, :capabilities)
   ```

   A `disk_pressure` item asks for more disk than the worker that failed it had. Free
   space on the Mac's scratch disk, or give it to a worker with more.
4. **Stuck, not waiting:** leased items whose lease time is long past, while
   `expire_leases` isn't running. Check that the control role is up
   (`bin/kamal app details`) and its log for `ExpireLeasesJob`.

### `lease_expiries`: work items lost their worker

A worker stopped heartbeating while holding work: it crashed, was killed, or lost its
connection. The items run again elsewhere. Look at the worker's log around the expiries.
Memory pressure (ffmpeg killed by the OS) and network drops are the usual causes.

### `disk:<name>`: a worker has less than 20 percent scratch free

The Mac keeps downloaded sources for a while to speed up retries. The agent prunes them
after each item. If a stopped run left files behind, stop the agent and empty
`<scratch>/work`; `<scratch>/sources` can be emptied too.

### `storage_errors`: uploads to the bucket failing

Check [Cloudflare's status](https://www.cloudflarestatus.com) for R2 first. Then check
that the token for `iglesium-video-engine` is still valid: in the dashboard under
**R2 → Manage API tokens**, or with `bin/kamal console` and
`MediaEngine::Storage.default.reachable?`. Items retry with backoff, so a short outage
heals itself.

### `webhook_errors`: deliveries to the app failing

The email shows the HTTP status codes. A `401`/`403` from IGLESIUM usually means its copy
of the signing secret is wrong; `5xx` or no answer means the app is down. Failed
deliveries are retried over about 33 hours ([webhooks.md](../webhooks.md)), so nothing is lost
if the app recovers within that time. To
inspect: `WebhookDelivery.where.not(status: "delivered").order(:id).last(5)`.

### `backup`: no backup in 26 hours

The email includes the last failure's reason. Run one by hand to see the full error:
`bin/kamal rake engine:backup:run`. Usual causes:

- the backup bucket's token was revoked
- the server's disk is full; the dump streams to the bucket, but Postgres itself needs
  space

### `backup_restore`: the weekly restore test failed or didn't run

Run it by hand: `bin/kamal rake engine:backup:verify`. It needs room for a second copy of
the database on the server. If a dump won't restore, take a new backup at once, and
check that the database itself is healthy.

## Rotating secrets

Change the value in 1Password (or in the plain secrets file, if you use one), then
`bin/kamal deploy`. Most values take effect on that deploy. These need more care:

| Secret | How |
| --- | --- |
| `PLAYBACK_TOKEN_SECRETS` | A list: the API signs with the first, and the edge Worker accepts all. Follow [cloudflare.md](cloudflare.md), "Replace the token secret". |
| `EDGE_SECRET` | Set it on the Worker (`wrangler secret put EDGE_SECRET`) and the API at the same time. In between, only on-demand frames fail. |
| R2 tokens | Create the new token, deploy with it, then delete the old one. Workers hold the video bucket's token too: update `worker.env` on the Mac, and the Linux workers' secrets. |
| Worker tokens | `bin/kamal rake engine:worker:create` a new worker, install its token, then `engine:worker:disable` the old one. |
| API keys | `engine:api_key:create`, switch the app over, then `engine:api_key:revoke`. |
| Playback signing keys | `engine:signing_key:rotate`. Old links work until they expire. |
| `AR_ENCRYPTION_*` | **Don't**, without a re-encryption plan: encrypted columns, backups included, become unreadable. |
| `POSTGRES_PASSWORD` | Change it inside Postgres first (`ALTER USER engine PASSWORD '...'`), then in the file, then deploy. |
| Origin certificate | Create a new one in the dashboard, update both PEM values (one line each, see [production.md](production.md)), `bin/kamal deploy`. |

## Rebuild the API server

If the server is lost, the encoded videos are safe in R2. Only the database needs
restoring.

1. Prepare a new server ([production.md](production.md), "The server"), and point the
   `engine` DNS record at it (`ENGINE_SERVER=<ip>` for the commands below).
2. Start only Postgres: `bin/kamal accessory boot db`.
3. Download the newest dump from `iglesium-video-engine-backups`. You can use the
   dashboard, or `aws s3 cp` with the backup token and the R2 endpoint. Restore it:

   ```sh
   scp engine-*.dump root@<ip>:/tmp/restore.dump
   ssh root@<ip> 'docker cp /tmp/restore.dump media-engine-api-db:/tmp/ &&
     docker exec media-engine-api-db pg_restore -U engine -d engine_production --no-owner --exit-on-error /tmp/restore.dump'
   ```

4. `bin/kamal setup`. The same `AR_ENCRYPTION_*` values are required.
5. Workers reconnect by themselves. Work that was leased when the backup was taken
   expires and runs again.
