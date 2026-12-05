// Package stages runs work items: fetch (download and probe the source), encode
// (one rung to CMAF HLS, uploading segments as ffmpeg writes them), assets (poster
// and thumbnail sprite), audio (the listening copy), transcribe and frame (one
// picture of a published video).
package stages

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
	"github.com/scervera/media-encoding-engine/worker/internal/source"
	"github.com/scervera/media-encoding-engine/worker/internal/storage"
	"github.com/scervera/media-encoding-engine/worker/internal/transcribe"
)

// Runner executes stages. One Runner is shared by all of the agent's slots.
type Runner struct {
	Tools      media.Tools
	Store      storage.Store
	ScratchDir string
	Source     source.Options
	HTTP       *http.Client
	Loudness   media.Loudness
	// VideoToolbox encodes in hardware. The host must have passed the check in
	// media.Tools.HasVideoToolbox.
	VideoToolbox bool
	// Transcription is nil on a host without Whisper.
	Transcription *transcribe.Engine
	// UploadConcurrency is how many segment uploads run at once per encode.
	UploadConcurrency int
	// PollInterval is how often the encode stage looks for finished segments.
	PollInterval time.Duration
	Log          *slog.Logger
}

// Run executes one item and returns its result for the engine. report takes
// progress from 0 to 100.
func (r *Runner) Run(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	switch item.Stage {
	case "fetch":
		return r.fetch(ctx, item, report)
	case "encode":
		return r.encode(ctx, item, report)
	case "assets":
		return r.assets(ctx, item, report)
	case "audio":
		return r.audio(ctx, item, report)
	case "frame":
		return r.frame(ctx, item)
	case "transcribe":
		return r.transcribe(ctx, item, report)
	default:
		return nil, failure.Permanent(failure.UnsupportedStage, "this worker does not run %q items", item.Stage)
	}
}

// common payload fields the engine adds to every item.
type basePayload struct {
	RunID          string `json:"run_id"`
	VideoID        string `json:"video_id"`
	SourceURL      string `json:"source_url"`
	TimeoutSeconds int    `json:"timeout_seconds"`
	MaxSourceBytes int64  `json:"max_source_bytes"`
	// FindSegmentCuts asks fetch whether the video could be copied into a rung.
	FindSegmentCuts bool `json:"find_segment_cuts"`
}

func decode(item *protocol.WorkItem, into any) error {
	if err := json.Unmarshal(item.Payload, into); err != nil {
		return failure.Permanent(failure.UnsupportedStage, "payload: %v", err)
	}
	return nil
}

// Timeout is the stage's time limit from its payload.
func Timeout(item *protocol.WorkItem) time.Duration {
	var p basePayload
	_ = json.Unmarshal(item.Payload, &p)
	if p.TimeoutSeconds <= 0 {
		return 2 * time.Hour
	}
	return time.Duration(p.TimeoutSeconds) * time.Second
}

// sourceDir holds a run's downloaded source, shared by its fetch and encode
// items when they land on the same worker.
func (r *Runner) sourceDir(runID string) (string, error) {
	if runID == "" || strings.ContainsAny(runID, `/\.`) {
		return "", failure.Permanent(failure.UnsupportedStage, "bad run_id %q", runID)
	}
	return filepath.Join(r.ScratchDir, "sources", runID), nil
}

// segmentSeconds is the engine's HLS segment length (the plan always uses it).
const segmentSeconds = 6

const verifiedMarker = "source.sha256"

// cachedSource returns the path of a verified source already on disk, or "".
func cachedSource(dir, wantSHA string) string {
	data, err := os.ReadFile(filepath.Join(dir, verifiedMarker))
	if err != nil {
		return ""
	}
	if got := strings.TrimSpace(string(data)); got == "" || (wantSHA != "" && got != wantSHA) {
		return ""
	}
	path := filepath.Join(dir, "source")
	if _, err := os.Stat(path); err != nil {
		return ""
	}
	return path
}

// ensureSource downloads the source unless a verified copy is cached.
func (r *Runner) ensureSource(ctx context.Context, p basePayload, wantSHA string, progress func(done, total int64)) (source.Result, bool, error) {
	dir, err := r.sourceDir(p.RunID)
	if err != nil {
		return source.Result{}, false, err
	}
	if path := cachedSource(dir, wantSHA); path != "" {
		info, _ := os.Stat(path)
		sum, _ := os.ReadFile(filepath.Join(dir, verifiedMarker))
		return source.Result{Path: path, Bytes: info.Size(), SHA256: strings.TrimSpace(string(sum))}, true, nil
	}
	opts := r.Source
	opts.Progress = progress
	if p.MaxSourceBytes > 0 {
		opts.MaxBytes = p.MaxSourceBytes
	}
	result, err := source.Download(ctx, r.HTTP, p.SourceURL, filepath.Join(dir, "source"), opts)
	if err != nil {
		return result, false, err
	}
	if wantSHA != "" && result.SHA256 != wantSHA {
		_ = os.Remove(result.Path)
		return result, false, failure.Permanent(failure.SourceUnreachable,
			"source changed since it was fetched (sha256 %s, expected %s)", result.SHA256, wantSHA)
	}
	if err := os.WriteFile(filepath.Join(dir, verifiedMarker), []byte(result.SHA256+"\n"), 0o600); err != nil {
		return result, false, failure.Transient(failure.DiskPressure, err, "record source checksum")
	}
	return result, false, nil
}

// PruneSources removes cached sources untouched for longer than ttl.
func (r *Runner) PruneSources(ttl time.Duration) {
	root := filepath.Join(r.ScratchDir, "sources")
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil || time.Since(info.ModTime()) < ttl {
			continue
		}
		if err := os.RemoveAll(filepath.Join(root, entry.Name())); err == nil {
			r.Log.Info("pruned cached source", "run_id", entry.Name())
		}
	}
}

// fetch downloads and probes the source. The engine records both as stages.
func (r *Runner) fetch(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	var p basePayload
	if err := decode(item, &p); err != nil {
		return nil, err
	}
	started := time.Now()
	result, cached, err := r.ensureSource(ctx, p, "", func(done, total int64) {
		if total > 0 {
			report(90 * float64(done) / float64(total))
		}
	})
	if err != nil {
		return nil, err
	}
	fetchSeconds := time.Since(started).Seconds()
	// Touch the directory so a fresh fetch is not pruned before its encodes run.
	_ = os.Chtimes(filepath.Dir(result.Path), time.Now(), time.Now())

	probeStarted := time.Now()
	probe, err := r.Tools.Probe(ctx, result.Path)
	if err != nil {
		return nil, err
	}
	var cuts []float64
	if summary := media.Summarize(probe); p.FindSegmentCuts && summary.VideoCodec == "h264" {
		keyframes, err := r.Tools.Keyframes(ctx, result.Path, summary.Start)
		if err != nil {
			return nil, err
		}
		cuts, _ = media.SegmentCuts(keyframes, summary.Duration, segmentSeconds)
	}
	report(100)
	r.Log.Info("source fetched", "run_id", p.RunID, "bytes", result.Bytes, "cached", cached,
		"fetch_seconds", fmt.Sprintf("%.1f", fetchSeconds))
	return map[string]any{
		"bytes":  result.Bytes,
		"sha256": result.SHA256,
		"probe":  probe,
		// Null when the video cannot be copied.
		"segment_cuts": cuts,
		"metrics": map[string]any{
			"fetch_seconds": round(fetchSeconds),
			"probe_seconds": round(time.Since(probeStarted).Seconds()),
			"cached":        cached,
		},
	}, nil
}

func round(v float64) float64 { return float64(int64(v*1000+0.5)) / 1000 }
