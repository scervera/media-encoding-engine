package transcribe

import (
	"context"
	"fmt"
	"path/filepath"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// Engine transcribes whole recordings.
type Engine struct {
	Detector    Detector
	Transcriber Transcriber
}

// Run transcribes a 16 kHz mono WAV. dir is scratch space. Audio without speech
// gives a transcript without segments.
func (e Engine) Run(ctx context.Context, wav, dir string, duration float64, opts Options, progress func(float64)) (Transcript, int, error) {
	t := Transcript{SchemaVersion: 1, Language: opts.Language, Duration: ms(duration), Segments: []Segment{}}
	speech, err := e.Detector.Detect(ctx, wav)
	if err != nil {
		return t, 0, err
	}
	var chunks []Chunk
	for i, span := range PlanChunks(speech, duration) {
		chunk := Chunk{Span: span, Path: filepath.Join(dir, fmt.Sprintf("chunk_%04d.wav", i))}
		if err := CutWAV(wav, chunk.Path, span); err != nil {
			return t, 0, failure.Transient(failure.DiskPressure, err, "cut audio")
		}
		chunks = append(chunks, chunk)
	}
	if len(chunks) == 0 {
		if t.Language == "" || t.Language == "auto" {
			t.Language = "und" // undetermined
		}
		t.Model, t.EngineVersion = "none", "none"
		return t, 0, nil
	}
	out, err := e.Transcriber.Transcribe(ctx, chunks, opts, progress)
	if err != nil {
		return t, 0, err
	}
	t.Language, t.Model, t.EngineVersion = out.Language, out.Model, out.EngineVersion
	for i, s := range out.Segments {
		s.ID = i
		t.Segments = append(t.Segments, s)
	}
	return t, out.Repeated, nil
}
