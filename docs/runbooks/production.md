# Production deploy

The API runs on one server with Kamal: the `web` role (Puma), the `control` role (Solid
Queue) and Postgres as an accessory. It is reached at `https://engine.iglesium.com` through
Cloudflare. Why it is set up this way: [decision 0012](../decisions/0012-production.md).

| | |
| --- | --- |
| Server | `107.6.54.18`, Ubuntu 24.04, x86_64, 2 vCPU, 2 GB. SSH as `root` with your key. Override with `ENGINE_SERVER`. |
| Config | [`api/config/deploy.yml`](../../api/config/deploy.yml), secrets mapped in [`api/.kamal/secrets`](../../api/.kamal/secrets) |
| Commands | `api/bin/kamal ...`: Kamal with the secrets file loaded |
| Linux workers | [`worker/config/deploy.yml`](../../worker/config/deploy.yml), none deployed yet (see the end) |

## Once

### 1. Cloudflare

All in the `iglesium.com` account.

1. **Backup bucket.** Create the bucket:

   ```sh
   cd edge && npx wrangler r2 bucket create iglesium-video-engine-backups
   ```

   Then create an R2 API token with **Object Read & Write** on that bucket only. It goes
   only to the API server, never to a worker.
2. **Origin certificate.** An existing Origin CA wildcard for `*.iglesium.com` works. To
   make one for this host only, go to **SSL/TLS → Origin Server → Create Certificate**, with
   RSA, hostname `engine.iglesium.com` and 15 years. Save the certificate and the private
   key in your password manager. The key is shown once.
3. **SSL mode.** Under **SSL/TLS → Overview**, choose **Full (strict)**. If other sites in
   the zone can't use Full (strict), add a Configuration Rule for `engine.iglesium.com`
   only.
4. **DNS.** Add an `A` record `engine` → `107.6.54.18`, proxied. (Already there.)

### 2. Secrets file

[`api/.env.production.example`](../../api/.env.production.example) lists every name. Keep
the values in a 1Password Environment, mounted as a local `.env` file at `.env.production`
in the project root, or in a plain file there with `chmod 600`. git and Docker builds
ignore it. Another path works with `MEDIA_ENGINE_SECRETS=<path>`.

`bin/kamal` parses the file itself rather than sourcing it in a shell: `NAME=value` per line,
quotes optional, nothing expanded. A certificate goes on **one line**, with a literal `\n`
where each line break was, which fits a single-line field. To make that line from a `.pem`
and copy it:

```sh
ruby -e 'print STDIN.read.strip.gsub("\n", "\\n")' < origin.pem | pbcopy
```

`bin/kamal` rebuilds the line breaks, also when a field turned them into spaces. Before
Kamal runs, it stops with a message naming the value if the certificate or key can't be
read, the key isn't the certificate's own, the key is encrypted, the certificate has
expired, or it doesn't cover the proxy's host in `config/deploy.yml` (a wildcard for
`*.iglesium.com` does). Otherwise kamal-proxy would refuse them only after the new app has booted, with
"no PEM data". Don't build the line with `echo`: zsh's `echo` turns `\n` back into real
line breaks.

| Name | Value |
| --- | --- |
| `POSTGRES_PASSWORD`, `SECRET_KEY_BASE`, `AR_ENCRYPTION_PRIMARY_KEY`, `AR_ENCRYPTION_KEY_DERIVATION_SALT` | New random values: `openssl rand -hex 32` (64 for `SECRET_KEY_BASE`). **Losing the AR encryption values makes encrypted columns unreadable, backups included.** |
| `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` | The token for `iglesium-video-engine` |
| `BACKUP_ACCESS_KEY_ID`, `BACKUP_SECRET_ACCESS_KEY` | The token for `iglesium-video-engine-backups` |
| `PLAYBACK_TOKEN_SECRETS`, `EDGE_SECRET` | The same values given to the edge Worker with `wrangler secret put` |
| `CLOUDFLARE_ANALYTICS_TOKEN` | The Account Analytics: Read token |
| `ALERT_EMAIL` | Where alerts go |
| `MAIL_FROM`, `SMTP_ADDRESS`, `SMTP_USERNAME`, `SMTP_PASSWORD` | Brevo: `smtp-relay.brevo.com`, port 587. The username is the SMTP login under **SMTP & API → SMTP**, the password an SMTP key. `MAIL_FROM` must be a verified sender or domain in Brevo. Leave `SMTP_ADDRESS` empty to only log alerts. |
| `ORIGIN_CERTIFICATE_PEM`, `ORIGIN_PRIVATE_KEY_PEM` | The origin certificate and key, each on one line as above. |
| `LINUX_WORKER_TOKEN` | Only for Linux workers |

### 3. The server

Add a 2 GB swap file. With 2 GB of memory, a deploy briefly runs the old and new containers
side by side.

```sh
ssh root@107.6.54.18 'fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile \
  && echo "/swapfile none swap sw 0 0" >> /etc/fstab && sysctl -w vm.swappiness=10 \
  && echo vm.swappiness=10 > /etc/sysctl.d/90-swappiness.conf'
```

Optionally, open 80 and 443 only to Cloudflare. The certificate already makes direct HTTPS
fail, so this only cuts noise. Keep 22 open to you.

### 4. First deploy

From `api/`, with everything committed and pushed:

```sh
bin/kamal setup          # installs Docker, starts Postgres and kamal-proxy, deploys
bin/kamal health         # metrics and failing checks as JSON
bin/kamal rake engine:alerts:test
bin/kamal rake engine:backup:run engine:backup:verify
```

`bin/kamal setup` creates the database and the `iglesium` tenant on first boot. Then:

- **Edge Worker:** set `ENGINE_API_URL` to `https://engine.iglesium.com` in
  `edge/wrangler.jsonc` and run `npx wrangler deploy`, so frames that don't exist yet can
  be made.
- **Mac worker:** create its token with `bin/kamal rake engine:worker:create NAME=mac-studio KIND=mac`.
  Set `ENGINE_API_URL=https://engine.iglesium.com` in `/usr/local/media-engine/worker.env`
  ([mac-worker.md](mac-worker.md)).
- **IGLESIUM:** [iglesium-cutover.md](iglesium-cutover.md).

## Every deploy

```sh
cd api && bin/kamal deploy
```

Migrations run when the new web container starts (`db:prepare`), before it takes traffic.
They must work with the code that is still running: add a column, ship, then use it; never
rename or drop in the same release.

The control role restarts too. Jobs in flight finish or retry, and work items are not
affected, because workers hold them.

| | |
| --- | --- |
| Logs | `bin/kamal logs` (web), `bin/kamal app logs -r control -f` |
| Console | `bin/kamal console` |
| Postgres | `bin/kamal accessory logs db`. psql: `ssh root@107.6.54.18 docker exec -it media-engine-api-db psql -U engine engine_production` |
| Roll back | `bin/kamal rollback <version>` (versions: `bin/kamal app containers`). Only across releases with no migration that the old code can't run on. |

## Linux workers

None run yet: the API server is too small to encode. To add one on a machine with Docker
and SSH:

```sh
cd api && bin/kamal rake engine:worker:create NAME=linux-1 KIND=linux   # token -> LINUX_WORKER_TOKEN
cd ../worker && WORKER_HOSTS=10.0.0.5 WORKER_SLOTS=2 bin/kamal setup
```

On stop, the agent hands its items back to the queue at once, so a deploy costs no retries.
