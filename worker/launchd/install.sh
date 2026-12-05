#!/usr/bin/env bash
# Installs or upgrades the Mac worker as a launchd service.
#
#   sudo worker/launchd/install.sh RELEASE.tar.gz SHA256
#
# Runs as the dedicated user _mediaengine from /usr/local/media-engine. Earlier
# releases stay in releases/, so a rollback is the same command with the old
# tarball. See docs/runbooks/mac-worker.md.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: sudo $0 RELEASE.tar.gz SHA256" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "run this with sudo" >&2; exit 1; }
[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "Apple silicon Macs only" >&2; exit 1; }
tarball=$1 sha=$2
here=$(cd "$(dirname "$0")" && pwd)
root=/usr/local/media-engine
user=_mediaengine
label=com.iglesium.media-worker
echo "$sha  $tarball" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $tarball" >&2; exit 1; }

# A role user: no password, no shell, no home.
if ! dscl . -read "/Users/$user" >/dev/null 2>&1; then
  taken=$(dscl . -list /Users UniqueID; dscl . -list /Groups PrimaryGroupID)
  id=350
  while grep -qE "[[:space:]]$id\$" <<<"$taken"; do id=$((id + 1)); done
  dscl . -create "/Groups/$user"
  dscl . -create "/Groups/$user" PrimaryGroupID "$id"
  dscl . -create "/Users/$user"
  dscl . -create "/Users/$user" UniqueID "$id"
  dscl . -create "/Users/$user" PrimaryGroupID "$id"
  dscl . -create "/Users/$user" UserShell /usr/bin/false
  dscl . -create "/Users/$user" NFSHomeDirectory /var/empty
  dscl . -create "/Users/$user" RealName "Media engine worker"
  dscl . -create "/Users/$user" Password '*'
  dscl . -create "/Users/$user" IsHidden 1
fi

# Root owns the programs; the worker can write only to scratch and log.
install -d -o root -g wheel -m 0755 "$root" "$root/releases"
install -d -o "$user" -g "$user" -m 0700 "$root/scratch"
install -d -o "$user" -g "$user" -m 0750 "$root/log"
version=$(tar -xzOf "$tarball" VERSION)
[[ $version =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad version in the release" >&2; exit 1; }
release=$root/releases/$version
rm -rf "$release.new"
install -d -o root -g wheel -m 0755 "$release.new"
tar -xzf "$tarball" -C "$release.new" VERSION worker-agent ffmpeg ffprobe \
  whisper-cli whisper-vad-speech-segments ggml-large-v3-turbo-q5_0.bin ggml-silero-v5.1.2.bin
chown -R root:wheel "$release.new"
chmod 0755 "$release.new"/{worker-agent,ffmpeg,ffprobe,whisper-cli,whisper-vad-speech-segments}
chmod 0644 "$release.new"/*.bin

install -o root -g wheel -m 0755 "$here/run-worker.sh" "$root/run-worker.sh"
install -o root -g wheel -m 0644 "$here/pf.conf" "$root/pf.conf"
if [ ! -f "$root/worker.env" ]; then
  install -o root -g "$user" -m 0640 "$here/worker.env.example" "$root/worker.env"
fi

launchctl bootout "system/$label" 2>/dev/null || true
launchctl bootout "system/$label-firewall" 2>/dev/null || true
# bootout can return while the old agent is still handing its items back.
for _ in $(seq 1 70); do launchctl print "system/$label" >/dev/null 2>&1 || break; sleep 1; done
rm -rf "$release"
mv "$release.new" "$release"
ln -sfn "$release" "$root/current"
for name in "$label" "$label-firewall"; do
  install -o root -g wheel -m 0644 "$here/$name.plist" "/Library/LaunchDaemons/$name.plist"
done
launchctl bootstrap system "/Library/LaunchDaemons/$label-firewall.plist"

# Hardware encoding must work for this user, not just for you. The agent repeats
# the check under launchd and logs "videotoolbox" when it starts.
capabilities=$(sudo -u "$user" env FFMPEG_PATH="$root/current/ffmpeg" FFPROBE_PATH="$root/current/ffprobe" \
  WHISPER_CPP_PATH="$root/current/whisper-cli" WHISPER_MODEL="$root/current/ggml-large-v3-turbo-q5_0.bin" \
  WHISPER_VAD_MODEL="$root/current/ggml-silero-v5.1.2.bin" SCRATCH_DIR="$root/scratch" "$root/current/worker-agent" -capabilities)
echo "$capabilities"
grep -q '"videotoolbox":true' <<<"$capabilities" ||
  echo "WARNING: no hardware encoder for $user; this worker will encode in software" >&2

if grep -qE '^(ENGINE_API_URL|WORKER_TOKEN|S3_ENDPOINT|OUTPUT_BUCKET|R2_ACCESS_KEY_ID|R2_SECRET_ACCESS_KEY)=$' "$root/worker.env"; then
  echo "Installed $version. Fill in $root/worker.env, then start it with:"
  echo "  sudo launchctl bootstrap system /Library/LaunchDaemons/$label.plist"
  exit 0
fi
launchctl bootstrap system "/Library/LaunchDaemons/$label.plist"
echo "Installed $version and started $label. Log: $root/log/worker.log"
