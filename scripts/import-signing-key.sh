#!/usr/bin/env bash
# Imports an app's playback signing key into the engine, from the macOS
# clipboard. Only the public half is kept.
#
#   scripts/import-signing-key.sh KID [TENANT]   # TENANT defaults to iglesium
#
# Start it first, then copy the key when it asks: copying the command after the
# key would replace the key on the clipboard. The key may be PEM, JWK, or either
# one in base64. The script checks that the clipboard holds a key before sending
# anything, and empties the clipboard afterwards.
set -euo pipefail
kid=${1:?usage: scripts/import-signing-key.sh KID [TENANT]}
tenant=${2:-iglesium}
host=${ENGINE_SERVER:-107.6.54.18}
[[ $kid =~ ^[A-Za-z0-9_-]{1,128}$ ]] || { echo "Bad key id: $kid" >&2; exit 1; }
[[ $tenant =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Bad tenant: $tenant" >&2; exit 1; }

# -s: anything pasted here by mistake is not shown.
read -rs -p "Copy the private signing key (do not paste it here), then press Enter: "
echo

# What the clipboard holds, never the key itself.
kind=$(pbpaste | ruby -rbase64 -e '
  t = STDIN.read.strip
  t = Base64.decode64(t) unless t.start_with?("{", "-----BEGIN")
  puts(t.start_with?("-----BEGIN") ? t.lines.first.strip : t.start_with?("{") ? "JWK" : "not a key")')
case $kind in
  -----BEGIN*|JWK) echo "Clipboard holds: $kind" ;;
  *) echo "The clipboard does not hold a key. Nothing was sent." >&2; exit 1 ;;
esac

pbpaste | ssh "root@$host" "docker exec -i \$(docker ps -q --filter label=service=media-engine-api --filter label=role=web | head -1) \
  bin/rails engine:signing_key:import TENANT=$tenant KID=$kid"
pbcopy < /dev/null
echo "Clipboard emptied."
