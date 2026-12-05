#!/usr/bin/env bash
# Writes .env from .env.example with fresh random secrets, for the local Docker
# stack. Names added to .env.example later are appended to an existing .env with
# their example values; values already in .env are kept, so it is safe to run
# again. Production secrets are separate: api/.env.production.example. Pinned tool versions live in:
#   api/.ruby-version, api/Gemfile.lock, worker/go.mod, docker-compose.yml image tags.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || cp .env.example .env

added=()
while IFS= read -r line; do
  name=${line%%=*}
  grep -qE "^${name}=" .env || added+=("$line")
done < <(grep -E '^[A-Z][A-Z0-9_]*=' .env.example)
if (( ${#added[@]} )); then
  { printf '\n# Added from .env.example by scripts/setup.sh on %s\n' "$(date +%Y-%m-%d)"
    printf '%s\n' "${added[@]}"; } >> .env
  for line in "${added[@]}"; do echo "Added ${line%%=*}"; done
fi

set_if_blank() {
  local name=$1 value=$2
  if grep -qE "^${name}=$" .env; then
    sed -i.bak "s|^${name}=$|${name}=${value}|" .env && rm -f .env.bak
    echo "Generated ${name}"
  fi
}

set_if_blank POSTGRES_PASSWORD "$(openssl rand -hex 24)"
set_if_blank SECRET_KEY_BASE "$(openssl rand -hex 64)"
set_if_blank AR_ENCRYPTION_PRIMARY_KEY "$(openssl rand -hex 32)"
set_if_blank AR_ENCRYPTION_KEY_DERIVATION_SALT "$(openssl rand -hex 32)"
set_if_blank PLAYBACK_TOKEN_SECRETS "$(openssl rand -hex 32)"
set_if_blank EDGE_SECRET "$(openssl rand -hex 32)"
set_if_blank GARAGE_RPC_SECRET "$(openssl rand -hex 32)"
set_if_blank GARAGE_ADMIN_TOKEN "$(openssl rand -hex 32)"
chmod 600 .env
echo ".env ready"
