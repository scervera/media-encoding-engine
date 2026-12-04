# Encode benchmark: MacBook Pro M4 Pro, 2026-12-04

**Provisional.** The production Mac Studio arrives in January 2027. Re-run this there
before trusting the speed and concurrency numbers. The quality scores carry over.

- **Machine:** M4 Pro (14 cores, one H.264 encode engine), 24 GB, macOS 27.2.1, on
  power, with ordinary background load (a backup was running).
- **ffmpeg:** 7.1.5 from `worker/launchd/build-ffmpeg.sh`.
- **Clip:** 2 minutes of a speaker at a podium, ending on a wide shot of the audience:
  NASA's 2026 Day of Remembrance (public domain), 4K scaled to 1080p. It stands in for
  a sermon. Repeat with real sermon footage.
- **Command:** `scripts/benchmark-encode.sh`, which uses the worker's own ffmpeg
  arguments and the API's rung table. VMAF compares each rung, scaled up to 1080p, with
  the source.

## Findings

- **`MAX_CONCURRENT_ENCODES=2`** on this machine. Two slots reach 92% of the hardware
  encoder's best throughput, and more than three gain nothing.
- **Quality floor:** a VideoToolbox rung's mean VMAF must be at least x264's on the same
  clip. Every rung passes at the spec's bitrates, by 2.8 points (1080p) to 7.0 (360p), so
  no rung needs more bitrate or x264.
- The worst 1% of frames, probably the cut to the wide shot, is lower with VideoToolbox
  at 480p (by 2.1) and 360p (by 3.7). Watch this on real footage.
- **VideoToolbox spends 2.3 to 3.3 times x264's bitrate** for that quality.
- **x264 is faster here:** 6.4 source minutes per minute against 3.8, but it uses the
  whole CPU. VideoToolbox leaves the CPU nearly idle for Whisper and the API. A Mac Studio
  has two or four encode engines, so compare again there. `VIDEOTOOLBOX_DISABLED=true`
  switches a Mac to x264.

## Results

| Rung | Encoder | Speed | Average kbps | Peak kbps | VMAF mean | VMAF worst 1% |
| --- | --- | --- | --- | --- | --- | --- |
| 1080p | h264_videotoolbox | 7.5x | 4790 | 5094 | 91.8 | 87.0 |
| 1080p | libx264 | 15.6x | 2080 | 4881 | 89.0 | 85.4 |
| 720p | h264_videotoolbox | 12.8x | 2949 | 3105 | 87.0 | 76.9 |
| 720p | libx264 | 17.1x | 937 | 2429 | 82.5 | 76.2 |
| 480p | h264_videotoolbox | 13.0x | 1550 | 1618 | 79.0 | 59.9 |
| 480p | libx264 | 20.1x | 466 | 1143 | 73.3 | 62.0 |
| 360p | h264_videotoolbox | 12.7x | 847 | 878 | 68.9 | 42.3 |
| 360p | libx264 | 21.2x | 256 | 609 | 61.9 | 46.0 |

| Encoder | Slots | Seconds for two full ladders | Source minutes per minute |
| --- | --- | --- | --- |
| h264_videotoolbox | 1 | 89.3 | 2.7 |
| h264_videotoolbox | 2 | 69.2 | 3.5 |
| h264_videotoolbox | 3 | 65.3 | 3.7 |
| h264_videotoolbox | 4 | 62.9 | 3.8 |
| h264_videotoolbox | 6 | 65.2 | 3.7 |
| libx264 | 1 | 43.0 | 5.6 |
| libx264 | 2 | 37.4 | 6.4 |
| libx264 | 3 | 40.3 | 6.0 |
| libx264 | 4 | 44.0 | 5.5 |
| libx264 | 6 | 44.7 | 5.4 |
