# 0008. How transcription works

**Status:** accepted, M4.

## Context

Whisper invents text in silence ("Thank you.") and can loop. whisper.cpp's built-in voice
detection stops that, but it removes the silence first, and the word times it then reports
count from the shortened audio. A caption can also stretch across a minute of silence.

## Decision

- **whisper.cpp v1.9.6**, pinned by commit, built with Metal for the Mac and for the CPU in
  the Linux image. Models are pinned by checksum.
- The worker finds speech with whisper.cpp's separate detector, cuts the audio at pauses of
  5 seconds or more (pieces of at most 10 minutes), and transcribes the pieces with voice
  detection off. Times are then exact, silence never reaches Whisper, and a loop cannot
  spread. A piece that still repeats itself is tried once more without context.
- The language is detected once, on the longest piece.
- **Every run gets a short punctuated prompt** in the spoken language (English, Spanish,
  French, Portuguese), followed by the request's vocabulary. Without it, some recordings
  came out with no punctuation or capitals at all, depending on where a piece started.
- **Model: large-v3-turbo, quantized (q5_0)** on the Mac. It was faster than the full model and its
  text was as close to MLX's. The Linux image has the small model: a fallback.
- **MLX is not used.** It was about 20% faster on the benchmark, which is not worth a Python
  runtime on the worker.
- **One work item per transcript.** It extracts its own 16 kHz audio, because the next item
  may run on another machine. The `audio` stage only writes the listening copy.
- **Transcription has its own slot.** Workers tell the engine which stages a slot takes
  (`stages` on claim), so a transcript does not wait behind the encodes.
- **The hosted API is off by default.** It sends the audio to a third party. When configured
  it takes over if the local run fails or uses half of its time limit.
- The raw output is kept: repeated text is reported in the stage's metrics, not removed, since a
  congregation may really sing the same line four times.

## Consequences

- A worker transcribes only when it has a model (`WHISPER_MODEL`). If no worker does, a
  requested transcript waits and the run stays open. The video is still `ready`.
- A video without sound gets `video.transcript.failed` with `no_audio`.
- Transcript events are stored as webhook deliveries. Sending them is M6.
