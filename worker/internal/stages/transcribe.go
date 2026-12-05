package stages

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
	"github.com/scervera/media-encoding-engine/worker/internal/transcribe"
)

type audioPayload struct {
	basePayload
	OutputPrefix string `json:"output_prefix"`
	// Language, Prompt and WordTimestamps are for transcribe only.
	Language       string `json:"language"`
	Prompt         string `json:"prompt"`
	WordTimestamps bool   `json:"word_timestamps"`
	Source         struct {
		SHA256 string `json:"sha256"`
	} `json:"source"`
}

// audioItem is what both audio stages start with: the payload, the source on disk
// and a work directory.
func (r *Runner) audioItem(ctx context.Context, item *protocol.WorkItem) (p audioPayload, src, dir string, cleanup func(), err error) {
	if err = decode(item, &p); err != nil {
		return
	}
	if p.OutputPrefix == "" {
		err = failure.Permanent(failure.UnsupportedStage, "%s payload has no output prefix", item.Stage)
		return
	}
	result, _, err := r.ensureSource(ctx, p.basePayload, p.Source.SHA256, nil)
	if err != nil {
		return
	}
	dir, cleanup, err = r.workDir(item)
	return p, result.Path, dir, cleanup, err
}

// audio writes audio/audio.m4a, the same loudness as the video's sound.
func (r *Runner) audio(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	p, src, dir, cleanup, err := r.audioItem(ctx, item)
	if err != nil {
		return nil, err
	}
	defer cleanup()
	started := time.Now()
	loudnorm, err := r.loudnorm(ctx, filepath.Dir(src), nil)
	if err != nil {
		return nil, err
	}
	report(40)
	file := filepath.Join(dir, "audio.m4a")
	if err := r.Tools.ListeningM4A(ctx, src, loudnorm, file); err != nil {
		return nil, err
	}
	report(90)
	info, err := os.Stat(file)
	if err != nil {
		return nil, failure.Transient(failure.EncodeFailed, err, "ffmpeg wrote no audio")
	}
	asset := Asset{Kind: "audio", Path: "audio/audio.m4a", Bytes: info.Size()}
	if err := r.Store.PutFile(ctx, p.OutputPrefix+asset.Path, file); err != nil {
		return nil, failure.Transient(failure.UploadFailed, err, "upload %s", asset.Path)
	}
	return map[string]any{
		"assets": []Asset{asset}, "metrics": map[string]any{"audio_seconds": round(time.Since(started).Seconds())},
	}, nil
}

// transcribe writes transcript/transcript.json and transcript/transcript.vtt.
func (r *Runner) transcribe(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	if r.Transcription == nil {
		return nil, failure.Permanent(failure.UnsupportedStage, "this worker does not transcribe")
	}
	p, src, dir, cleanup, err := r.audioItem(ctx, item)
	if err != nil {
		return nil, err
	}
	defer cleanup()
	probe, err := r.Tools.Probe(ctx, src)
	if err != nil {
		return nil, err
	}
	duration := media.Summarize(probe).Duration
	wav := filepath.Join(dir, "audio.wav")
	if err := r.Tools.SpeechWAV(ctx, src, wav); err != nil {
		return nil, err
	}
	report(5)

	started := time.Now()
	transcript, repeated, err := r.Transcription.Run(ctx, wav, dir, duration,
		transcribe.Options{Language: p.Language, Prompt: p.Prompt}, func(percent float64) { report(5 + 0.9*percent) })
	if err != nil {
		return nil, err
	}
	seconds := time.Since(started).Seconds()
	vtt := transcribe.VTT(transcript.Segments)
	if !p.WordTimestamps {
		transcript = transcript.WithoutWords()
	}
	data, err := json.Marshal(transcript)
	if err != nil {
		return nil, err
	}
	assets := []Asset{
		{Kind: "transcript_json", Path: "transcript/transcript.json", Bytes: int64(len(data))},
		{Kind: "transcript_vtt", Path: "transcript/transcript.vtt", Bytes: int64(len(vtt))},
	}
	for i, body := range [][]byte{data, []byte(vtt)} {
		if err := r.Store.PutBytes(ctx, p.OutputPrefix+assets[i].Path, body); err != nil {
			return nil, failure.Transient(failure.UploadFailed, err, "upload %s", assets[i].Path)
		}
	}
	r.Log.Info("transcribed", "run_id", p.RunID, "language", transcript.Language, "model", transcript.Model,
		"segments", len(transcript.Segments), "seconds", round(seconds), "speed_ratio", round(duration/seconds), "longest_repeat", repeated)
	return map[string]any{
		"assets":     assets,
		"transcript": map[string]any{"language": transcript.Language, "model": transcript.Model, "duration_seconds": transcript.Duration},
		"metrics": map[string]any{
			"transcribe_seconds": round(seconds), "speed_ratio": round(duration / seconds),
			"segments": len(transcript.Segments), "longest_repeat": repeated,
		},
	}, nil
}
