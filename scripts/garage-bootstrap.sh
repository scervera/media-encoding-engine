#!/usr/bin/env bash
# Prepares a fresh Garage node for local development and CI: assigns the
# single-node layout, imports a fixed dev/CI access key, and creates the output
# buckets. Safe to run more than once.
#
#   scripts/garage-bootstrap.sh                  # uses: docker compose exec -T -e RUST_LOG=warn garage /garage
#   GARAGE="docker exec -e RUST_LOG=warn garage /garage" scripts/garage-bootstrap.sh
#
# The key below is for Garage on a developer machine or CI runner only. It never
# reaches R2 or production.
set -euo pipefail

GARAGE=${GARAGE:-"docker compose exec -T -e RUST_LOG=warn garage /garage"}
KEY_ID=${GARAGE_KEY_ID:-GK0000000000000000000000de}
SECRET=${GARAGE_SECRET_KEY:-0000000000000000000000000000000000000000000000000000000000000dev}
# iglesium-app-sources-dev stands in for IGLESIUM's own bucket in the pipeline test.
BUCKETS=${GARAGE_BUCKETS:-"iglesium-video-engine-dev iglesium-video-engine-test iglesium-app-sources-dev iglesium-video-engine-backups-dev"}
CAPACITY=${GARAGE_CAPACITY:-10G}

garage() { $GARAGE "$@"; }

echo "Waiting for Garage..."
for _ in $(seq 1 60); do
  garage status >/dev/null 2>&1 && break
  sleep 1
done
garage status >/dev/null

if garage layout show 2>/dev/null | grep -q "No nodes currently have a role"; then
  node_id=$(garage node id -q | cut -d@ -f1)
  echo "Assigning layout to node ${node_id:0:16}"
  garage layout assign -z dc1 -c "$CAPACITY" "$node_id" >/dev/null
  version=$(garage layout show | sed -n 's/.*apply --version \([0-9]*\).*/\1/p' | head -1)
  garage layout apply --version "${version:-1}" >/dev/null
else
  echo "Layout already applied"
fi

if garage key info "$KEY_ID" >/dev/null 2>&1; then
  echo "Key $KEY_ID already present"
else
  garage key import --yes -n media-engine-dev "$KEY_ID" "$SECRET" >/dev/null
  echo "Imported key $KEY_ID"
fi

for bucket in $BUCKETS; do
  if garage bucket info "$bucket" >/dev/null 2>&1; then
    echo "Bucket $bucket already present"
  else
    garage bucket create "$bucket" >/dev/null
    echo "Created bucket $bucket"
  fi
  garage bucket allow --read --write --owner "$bucket" --key "$KEY_ID" >/dev/null
done

echo "Garage ready: endpoint http://localhost:3900, region garage, key $KEY_ID"
