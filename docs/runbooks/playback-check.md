# Playback check

Checks a processed video in real players: the first rung on its own, the full ladder,
seeking, and quality switching (acceptance criteria 2 and 3).

```sh
docker compose --profile dev up -d          # with at least one ready video
scripts/playback-check.sh vid_...           # prints the address to open
```

Open the address, press **Run the checks**, and look for ticks. Results also appear in the
terminal.

| Browser | Address | Player tested |
| --- | --- | --- |
| Chrome, Firefox, Safari on macOS | `http://localhost:8088/` | hls.js |
| Safari on macOS | `http://localhost:8088/?native` | Safari's own HLS |
| iPhone or iPad, same Wi-Fi | `http://<this Mac's address>:8088/` | hls.js (iOS 17.1 and later) |
| iPhone or iPad, same Wi-Fi | `http://<this Mac's address>:8088/?native` | Safari's own HLS |

Safari's own player picks the quality itself, so the page cannot check switching there.
Watch for a visible jump or stall while it moves up from 360p.

## Results

| Date | Browser | Result |
| --- | --- | --- |
| 2026-12-04 | Chrome on macOS, hls.js 1.7.4 | Pass (360p to 1080p) |
| 2026-12-04 | Safari 27.2 on macOS, own player | Pass |
| 2026-12-04 | Safari on iOS, hls.js | Run by hand; every hls.js run logged passed, but the log does not name the device |
| | Safari on iOS, own player | Not confirmed |
