# Mac worker

The Mac runs the worker agent natively under launchd, because VideoToolbox and
Metal are not reachable from Docker. The agent only makes outbound HTTPS calls.

## Install or upgrade

On any Apple silicon Mac with the Xcode command line tools, Go, cmake and pkg-config:

```sh
worker/launchd/package.sh v0.2.0 /tmp/release      # prints the tarball's SHA-256
```

On the worker Mac, from a checkout of the same commit:

```sh
sudo worker/launchd/install.sh media-worker-v0.2.0-darwin-arm64.tar.gz <sha256>
```

The first install creates `/usr/local/media-engine/worker.env` and stops. Create a
token with `bin/rails engine:worker:create NAME=mac-studio KIND=mac`, fill the file
in, then run the `launchctl bootstrap` command the installer printed.

The installer prints the detected capabilities. `"videotoolbox":true` must be there.
Check it again in the first `worker starting` log line, which is the check made
under launchd itself.

To roll back, run the installer with the previous tarball and its checksum.

## What is where

| Path under `/usr/local/media-engine` | What |
| --- | --- |
| `current` → `releases/<version>` | `worker-agent`, `ffmpeg`, `ffprobe`, whisper.cpp and its models (owned by root) |
| `worker.env` | Settings and secrets, readable by root and `_mediaengine` |
| `log/worker.log` | JSON log, rotated at 50 MB, five old files kept |
| `log/launchd.log` | Startup errors and crashes only |
| `scratch/` | Sources and segments in progress; safe to delete while stopped |

```sh
sudo launchctl print system/com.iglesium.media-worker         # state, last exit code
sudo launchctl kickstart -k system/com.iglesium.media-worker  # restart after editing worker.env
sudo launchctl bootout system/com.iglesium.media-worker       # stop
sudo pfctl -a com.apple/media-engine -s rules                 # firewall rules
```

Stopping the agent hands its items back to the queue.

## Scratch on another volume

Sources and segments in progress can live on an external drive instead of the
startup disk. The programs and logs stay in `/usr/local/media-engine`; the log is
capped at about 300 MB.

```sh
sudo launchctl bootout system/com.iglesium.media-worker
# External drives ignore file owners by default, which would let any user read the
# sources. Turn ownership on so the folder below is private to the worker.
sudo diskutil enableOwnership "/Volumes/Server HD"
sudo install -d -o _mediaengine -g _mediaengine -m 0700 "/Volumes/Server HD/media-engine/scratch"
echo 'SCRATCH_DIR="/Volumes/Server HD/media-engine/scratch"' | sudo tee -a /usr/local/media-engine/worker.env
sudo rm -rf /usr/local/media-engine/scratch/*   # the old files; their items were handed back
sudo launchctl bootstrap system /Library/LaunchDaemons/com.iglesium.media-worker.plist
```

When the drive is not mounted, the worker does not start and writes
`scratch folder missing or not writable` to `log/launchd.log`, then tries again
every 30 seconds. It never falls back to the startup disk. If that message
continues while the drive is mounted, give `/usr/local/media-engine/run-worker.sh`
Full Disk Access (System Settings → Privacy & Security), since macOS can block
background services from external drives.

## Power settings

`run-worker.sh` keeps the Mac awake while the agent runs. Set these once so that it
also comes back after a power cut:

```sh
sudo pmset -a sleep 0 disksleep 0 autorestart 1
```

FileVault blocks an unattended start: after a power cut the Mac waits for a password
before launchd runs anything. Decide between disk encryption and unattended restart.

## Storage host when the API also runs on this Mac

Source URLs are signed for the API's `S3_ENDPOINT` host, and the host is part of the
signature. With R2 nothing is needed. With Garage in Compose, the API signs for
`garage`, which only resolves inside Docker, so set `S3_ENDPOINT` in `.env` to an
address both sides reach, such as `http://<this Mac's LAN address>:3900`.

## Setting the concurrency

`MAX_CONCURRENT_ENCODES` comes from `scripts/benchmark-encode.sh` on this machine.
Results are in [`docs/benchmarks/`](../benchmarks/).
