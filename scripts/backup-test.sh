#!/usr/bin/env bash
# The nightly database backup and its restore test, on a running Compose stack
# (set up as for scripts/pipeline-test.sh): back up to the backup bucket, restore
# the dump into a scratch database, and check that a backup into the output
# bucket is refused.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }
# Garage has one dev key; in production the backup bucket has its own token.
backup_env=(-e BACKUP_ENABLED=true -e BACKUP_BUCKET=iglesium-video-engine-backups-dev
            -e BACKUP_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID:-GK0000000000000000000000de}"
            -e BACKUP_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY:-0000000000000000000000000000000000000000000000000000000000000dev}")
rails() { docker compose exec -T "${backup_env[@]}" api bin/rails "$@"; }

echo "Backing up..."
out=$(rails engine:backup:run) || fail "backup: $out"
echo "$out"
echo "$out" | grep -Eq "^Backed up [1-9][0-9]+ bytes to backups/engine-[0-9]{8}T[0-9]{6}Z\.dump$" || fail "unexpected output: $out"

echo "Restoring into a scratch database..."
out=$(rails engine:backup:verify) || fail "restore: $out"
echo "$out"

status=$(rails runner 'b = DatabaseBackup.order(:id).last; print [b.status, b.verified_at.present?, b.verify_error.inspect].join(" ")')
[ "$status" = "succeeded true nil" ] || fail "backup record: $status"
leftover=$(docker compose exec -T postgres psql -U engine -d engine_production -tAc \
  "SELECT count(*) FROM pg_database WHERE datname = 'engine_restore_check'")
[ "$leftover" = "0" ] || fail "the scratch database was left behind"

echo "Refusing the output bucket..."
if docker compose exec -T "${backup_env[@]}" -e BACKUP_BUCKET="${OUTPUT_BUCKET:-iglesium-video-engine-dev}" api \
    bin/rails engine:backup:run >/dev/null 2>&1; then
  fail "a backup into the output bucket was allowed"
fi

echo "PASS: backup and restore"
