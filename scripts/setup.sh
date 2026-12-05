#!/usr/bin/env bash
# Writes the secrets files from their examples, with fresh random values where
# a value is generated. Names added to an example later are appended to an
# existing file with their example values. Values already in a file are never
# changed, so it is safe to run again.
#
#   scripts/setup.sh              # .env, for the local Docker stack (and CI)
#   scripts/setup.sh production   # .env.production, for bin/kamal, from
#                                 # api/.env.production.example
#
# The production file is a starting point for 1Password: import it into the
# Environment, delete the plain file, and mount the Environment at the same path
# (docs/runbooks/production.md, "Secrets file"). Once it is mounted, this script
# leaves it alone.
#
# Pinned tool versions live in api/.ruby-version, api/Gemfile.lock,
# worker/go.mod and the docker-compose.yml image tags.
set -euo pipefail
cd "$(dirname "$0")/.."

target=${1:-dev}
case "$target" in
  dev) file=.env example=.env.example ;;
  production) file=.env.production example=api/.env.production.example ;;
  *) echo "usage: scripts/setup.sh [production]" >&2; exit 2 ;;
esac

if [[ -e "$file" && ! -f "$file" ]]; then
  # 1Password mounts its Environment as a named pipe. Writing to it would hand
  # these values to whatever reads it next, and change nothing in 1Password.
  echo "$file is mounted from 1Password: change values there, not here." >&2
  exit 1
fi

new_file=false
if [[ ! -f "$file" ]]; then
  (umask 077 && cp "$example" "$file")
  new_file=true
fi
chmod 600 "$file"

added=()
while IFS= read -r line; do
  name=${line%%=*}
  grep -qE "^${name}=" "$file" || added+=("$line")
done < <(grep -E '^[A-Z][A-Z0-9_]*=' "$example")
if (( ${#added[@]} )); then
  { printf '\n# Added from %s by scripts/setup.sh on %s\n' "$example" "$(date +%Y-%m-%d)"
    printf '%s\n' "${added[@]}"; } >> "$file"
  for line in "${added[@]}"; do echo "Added ${line%%=*}"; done
fi

set_if_blank() {
  local name=$1 value=$2
  if grep -qE "^${name}=$" "$file"; then
    sed -i.bak "s|^${name}=$|${name}=${value}|" "$file" && rm -f "$file.bak"
    echo "Generated ${name}"
  fi
}

set_if_blank POSTGRES_PASSWORD "$(openssl rand -hex 24)"
set_if_blank SECRET_KEY_BASE "$(openssl rand -hex 64)"

if [[ "$target" == dev ]]; then
  set_if_blank AR_ENCRYPTION_PRIMARY_KEY "$(openssl rand -hex 32)"
  set_if_blank AR_ENCRYPTION_KEY_DERIVATION_SALT "$(openssl rand -hex 32)"
  set_if_blank PLAYBACK_TOKEN_SECRETS "$(openssl rand -hex 32)"
  set_if_blank EDGE_SECRET "$(openssl rand -hex 32)"
  set_if_blank GARAGE_RPC_SECRET "$(openssl rand -hex 32)"
  set_if_blank GARAGE_ADMIN_TOKEN "$(openssl rand -hex 32)"
  echo ".env ready"
  exit 0
fi

# Production. New encryption keys only for a new file: keys that differ from
# the ones the database was written with make its encrypted columns unreadable.
if $new_file; then
  set_if_blank AR_ENCRYPTION_PRIMARY_KEY "$(openssl rand -hex 32)"
  set_if_blank AR_ENCRYPTION_KEY_DERIVATION_SALT "$(openssl rand -hex 32)"
fi

blank=$(grep -E '^[A-Z][A-Z0-9_]*=$' "$file" | cut -d= -f1 | tr '\n' ' ' || true)
cat <<EOF
$file ready (chmod 600, ignored by git and Docker builds).
Still blank: ${blank:-nothing}
  PLAYBACK_TOKEN_SECRETS, EDGE_SECRET: the values already on the edge Worker.
    Copy them from 1Password; new ones would break playback links.
  The R2 and backup tokens, CLOUDFLARE_ANALYTICS_TOKEN, ALERT_EMAIL, Brevo's
    SMTP login and key, and the origin certificate and key (one line each).
  LINUX_WORKER_TOKEN only when deploying Linux workers.
Then import it into the 1Password Environment, delete this plain file, and
mount the Environment at $file.
EOF
