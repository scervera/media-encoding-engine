package media

import (
	"bytes"
	"context"
	"os/exec"
	"path/filepath"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// SpeechWAV writes the first audio stream as 16 kHz mono PCM for transcription,
// with a plain 44-byte header. Audio that starts late is padded, so times match the
// video's.
func (t Tools) SpeechWAV(ctx context.Context, source, dest string) error {
	return t.audio(ctx, source, dest, "-af", "aresample=async=1:first_pts=0", "-ac", "1", "-ar", "16000",
		"-c:a", "pcm_s16le", "-fflags", "+bitexact", "-flags:a", "+bitexact", "-f", "wav")
}

// ListeningM4A writes the audio artifact: AAC-LC stereo, 48 kHz, 128 kbps.
func (t Tools) ListeningM4A(ctx context.Context, source, loudnorm, dest string) error {
	args := []string{"-ac", "2", "-ar", "48000", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", "-f", "mp4"}
	if loudnorm != "" {
		args = append([]string{"-af", loudnorm}, args...)
	}
	return t.audio(ctx, source, dest, args...)
}

func (t Tools) audio(ctx context.Context, source, dest string, output ...string) error {
	abs, err := filepath.Abs(source)
	if err != nil {
		return err
	}
	args := append([]string{"-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-protocol_whitelist", "file",
		"-i", "file:" + abs, "-map", "0:a:0", "-vn", "-map_metadata", "-1", "-map_chapters", "-1"}, output...)
	cmd := exec.CommandContext(ctx, t.FFmpeg, append(args, dest)...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return failure.Transient(failure.EncodeFailed, err, "extract audio: %s", tail(stderr.String(), 400))
	}
	return nil
}
