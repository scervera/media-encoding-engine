# Transcription benchmark: MacBook Pro M4 Pro, 2026-12-04

**Provisional**, like the [encode benchmark](2026-12-04-m4-pro-encode.md). Re-run it on the
Mac Studio with real sermon footage:

```sh
scripts/benchmark-transcribe.sh RECORDING VIDEO TOOLS_DIR
```

- **Recording:** 45 minutes of one reader, from LibriVox's *The Art of War* (public domain).
  It is cleaner than a sermon: no room echo, music or congregation.
- **Encoding load:** two 1080p VideoToolbox encodes, as in the worker's two slots.

| Engine and model | Alone | While encoding |
| --- | --- | --- |
| whisper.cpp, large-v3-turbo q5_0 (**used**) | 117 s (23x) | 143 s (19x) |
| whisper.cpp, large-v3-turbo | 142 s (19x) | 153 s (18x) |
| MLX, large-v3-turbo | 94 s (29x) | not run |

The goal was a transcript within minutes of the audio being ready. It is met, also while
encoding. The whisper.cpp times include extracting the audio and finding the speech (6 s);
MLX's are for transcription only. These runs predate the punctuated prompt, with which
q5_0 took 122 s alone.

No run looped, and the 60-second silence fixture gives an empty transcript.

The Linux image's small model, on a container sharing this Mac's CPU with an encode, ran at
1.7x real time on a 20-second clip. Use it as a fallback only.
