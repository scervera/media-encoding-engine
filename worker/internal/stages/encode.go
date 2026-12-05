package stages

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"sync"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

type encodePayload struct {
	basePayload
	Rung           media.Rung      `json:"rung"`
	SegmentSeconds int             `json:"segment_seconds"`
	FrameRate      int             `json:"frame_rate"`
	Filters        media.Filters   `json:"filters"`
	SegmentCuts    []float64       `json:"segment_cuts"`
	HasAudio       bool            `json:"has_audio"`
	OutputPrefix   string          `json:"output_prefix"`
	Loudness       *media.Loudness `json:"loudness"`
	Source         struct {
		Bytes  int64  `json:"bytes"`
		SHA256 string `json:"sha256"`
	} `json:"source"`
}

// Rendition is what the engine records for a published rung. It is also
// uploaded as rendition.json next to the rung playlist, so a retried item
// whose upload already finished can complete without encoding again.
type Rendition struct {
	Width            int     `json:"width,omitempty"` // no size or frame rate for audio
	Height           int     `json:"height,omitempty"`
	Codec            string  `json:"codec"`
	Codecs           string  `json:"codecs"`
	PeakBandwidth    int64   `json:"peak_bandwidth"`
	AverageBandwidth int64   `json:"average_bandwidth"`
	FrameRate        float64 `json:"frame_rate,omitempty"`
	Bytes            int64   `json:"bytes"`
	SegmentCount     int     `json:"segment_count"`
	PlaylistPath     string  `json:"playlist_path"`
}

var segmentName = regexp.MustCompile(`^seg_(\d{5,})\.m4s$`)

// firstSegment is kept on disk for the output probe (ffmpeg runs with -start_number 1).
const firstSegment = "seg_00001.m4s"

func (r *Runner) encode(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	var p encodePayload
	if err := decode(item, &p); err != nil {
		return nil, err
	}
	if p.Rung.Name == "" || p.OutputPrefix == "" || (p.Rung.AudioOnly() && !p.HasAudio) ||
		(!p.Rung.AudioOnly() && p.Rung.Width <= 0) {
		return nil, failure.Permanent(failure.UnsupportedStage, "encode payload is missing the rung or output prefix")
	}
	playlistKey := p.OutputPrefix + "index.m3u8"
	renditionKey := p.OutputPrefix + "rendition.json"

	// A previous attempt may have uploaded everything and lost its lease before
	// completing. The playlist is uploaded last, so its presence means done.
	if done, err := r.alreadyPublished(ctx, playlistKey, renditionKey); err != nil {
		return nil, err
	} else if done != nil {
		r.Log.Info("rung already published; completing without encoding", "rung", p.Rung.Name, "run_id", p.RunID)
		report(100)
		return map[string]any{"rendition": done, "metrics": map[string]any{"skipped": true}}, nil
	}

	src, cached, err := r.ensureSource(ctx, p.basePayload, p.Source.SHA256, nil)
	if err != nil {
		return nil, err
	}
	probe, err := r.Tools.Probe(ctx, src.Path)
	if err != nil {
		return nil, err
	}
	summary := media.Summarize(probe)
	duration := summary.Duration

	spec := media.EncodeSpec{
		Source: src.Path, Rung: p.Rung, FrameRate: p.FrameRate, SegmentSeconds: p.SegmentSeconds,
		Filters: p.Filters, HasAudio: p.HasAudio, Encoder: r.encoder(item, p.Rung), SegmentCuts: p.SegmentCuts, UntaggedHD: summary.UntaggedHD,
	}
	if p.HasAudio {
		spec.Loudnorm, err = r.loudnorm(ctx, filepath.Dir(src.Path), p.Loudness)
		if err != nil {
			return nil, err
		}
	}

	outDir, cleanup, err := r.workDir(item)
	if err != nil {
		return nil, err
	}
	defer cleanup()
	spec.OutDir = outDir

	encodeCtx, cancelEncode := context.WithCancel(ctx)
	defer cancelEncode()
	up := newUploader(r, p.OutputPrefix, outDir, cancelEncode)
	stopWatching := up.watch(encodeCtx)

	started := time.Now()
	encodeErr := r.Tools.Encode(encodeCtx, spec, func(pr media.Progress) {
		if duration > 0 {
			report(min(95, 95*pr.OutTimeSeconds/duration))
		}
	})
	stopWatching()
	if uploadErr := up.err(); uploadErr != nil {
		return nil, uploadErr
	}
	if encodeErr != nil {
		return nil, encodeErr
	}
	encodeSeconds := time.Since(started).Seconds()

	// ffmpeg has exited, so every segment on disk is complete.
	if err := up.sweep(ctx, true); err != nil {
		return nil, err
	}
	rendition, err := r.describe(ctx, outDir, p, up.sizes())
	if err != nil {
		return nil, err
	}
	renditionJSON, _ := json.Marshal(rendition)

	// init.mp4, then rendition.json, then the playlist last: a listed rung is
	// always complete.
	if err := r.Store.PutFile(ctx, p.OutputPrefix+"init.mp4", filepath.Join(outDir, "init.mp4")); err != nil {
		return nil, failure.Transient(failure.UploadFailed, err, "upload init segment")
	}
	if err := r.Store.PutBytes(ctx, renditionKey, renditionJSON); err != nil {
		return nil, failure.Transient(failure.UploadFailed, err, "upload rendition.json")
	}
	if err := r.Store.PutFile(ctx, playlistKey, filepath.Join(outDir, "index.m3u8")); err != nil {
		return nil, failure.Transient(failure.UploadFailed, err, "upload rung playlist")
	}
	report(100)

	speed := 0.0
	if encodeSeconds > 0 {
		speed = duration / encodeSeconds
	}
	r.Log.Info("rung encoded", "run_id", p.RunID, "rung", p.Rung.Name, "segments", rendition.SegmentCount,
		"encode_seconds", round(encodeSeconds), "speed_ratio", round(speed), "encoder", spec.Encoder, "source_cached", cached)
	return map[string]any{
		"rendition": rendition,
		"metrics": map[string]any{
			"encode_seconds": round(encodeSeconds), "speed_ratio": round(speed),
			"encoder": string(spec.Encoder), "source_cached": cached, "loudnorm": spec.Loudnorm != "",
		},
	}, nil
}

// encoder copies video that already fits the rung, else picks hardware when the
// host has it. A retried item uses x264, so a source that cannot be copied or that
// VideoToolbox cannot handle still gets encoded.
func (r *Runner) encoder(item *protocol.WorkItem, rung media.Rung) media.Encoder {
	switch {
	case rung.AudioOnly():
		return media.AAC
	case item.Attempt > 1:
		return media.X264
	case rung.Remux:
		return media.Copy
	case r.VideoToolbox:
		return media.VideoToolbox
	}
	return media.X264
}

func (r *Runner) alreadyPublished(ctx context.Context, playlistKey, renditionKey string) (*Rendition, error) {
	exists, err := r.Store.Exists(ctx, playlistKey)
	if err != nil {
		return nil, failure.Transient(failure.UploadFailed, err, "check for an existing playlist")
	}
	if !exists {
		return nil, nil
	}
	data, err := r.Store.Get(ctx, renditionKey)
	if err != nil {
		return nil, nil // playlist without rendition.json: encode again
	}
	var rendition Rendition
	if json.Unmarshal(data, &rendition) != nil || rendition.SegmentCount == 0 {
		return nil, nil
	}
	return &rendition, nil
}

// loudnorm measures the source once (cached beside it) and returns the second
// pass filter, or "" when disabled or the audio is silent.
func (r *Runner) loudnorm(ctx context.Context, dir string, override *media.Loudness) (string, error) {
	target := r.Loudness
	if override != nil {
		target = *override
	}
	target = target.WithDefaults()
	if target.Disabled {
		return "", nil
	}
	cache := filepath.Join(dir, fmt.Sprintf("loudnorm_%g_%g_%g.json", target.I, target.TP, target.LRA))
	var m media.LoudnessMeasurement
	if data, err := os.ReadFile(cache); err == nil && json.Unmarshal(data, &m) == nil {
		return media.LoudnormFilter(target, m), nil
	}
	m, err := r.Tools.MeasureLoudness(ctx, filepath.Join(dir, "source"), target)
	if err != nil {
		return "", err
	}
	if data, err := json.Marshal(m); err == nil {
		_ = os.WriteFile(cache, data, 0o600)
	}
	return media.LoudnormFilter(target, m), nil
}

// describe reads the finished rung's values from the encoded output.
func (r *Runner) describe(ctx context.Context, outDir string, p encodePayload, sizes map[string]int64) (Rendition, error) {
	text, err := os.ReadFile(filepath.Join(outDir, "index.m3u8"))
	if err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "ffmpeg wrote no playlist")
	}
	playlist, err := media.ParsePlaylist(string(text))
	if err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "parse rung playlist")
	}
	if !playlist.EndList || len(playlist.Segments) == 0 {
		return Rendition{}, failure.Transient(failure.EncodeFailed, nil, "rung playlist is incomplete")
	}
	peak, average, err := media.Bandwidth(playlist.Segments, sizes)
	if err != nil {
		return Rendition{}, failure.Transient(failure.UploadFailed, err, "segment missing from upload")
	}
	init, err := os.ReadFile(filepath.Join(outDir, "init.mp4"))
	if err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "ffmpeg wrote no init segment")
	}
	codecs, err := media.Codecs(init)
	if err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "read codecs")
	}

	total := int64(len(init))
	for _, s := range playlist.Segments {
		total += sizes[s.URI]
	}
	rendition := Rendition{
		Codec: "h264", Codecs: codecs, PeakBandwidth: peak, AverageBandwidth: average,
		Bytes: total, SegmentCount: len(playlist.Segments), PlaylistPath: "hls/" + p.Rung.Name + "/index.m3u8",
	}
	if p.Rung.AudioOnly() {
		rendition.Codec = "aac"
		return rendition, nil
	}

	// Probe init + first segment for the real dimensions and frame rate.
	first := filepath.Join(outDir, playlist.Segments[0].URI)
	sample := filepath.Join(outDir, "probe.mp4")
	if err := concatFiles(sample, filepath.Join(outDir, "init.mp4"), first); err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "assemble probe sample")
	}
	probe, err := r.Tools.Probe(ctx, sample)
	if err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "probe encoded output")
	}
	video, err := videoStream(probe)
	if err != nil {
		return Rendition{}, failure.Transient(failure.EncodeFailed, err, "probe encoded output")
	}
	rendition.Width, rendition.Height = video.Width, video.Height
	rendition.FrameRate = video.frameRate(float64(p.FrameRate))
	return rendition, nil
}

type probedVideo struct {
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	AvgFrameRate string `json:"avg_frame_rate"`
	RFrameRate   string `json:"r_frame_rate"`
}

func (v probedVideo) frameRate(fallback float64) float64 {
	for _, value := range []string{v.RFrameRate, v.AvgFrameRate} {
		var num, den float64
		if n, _ := fmt.Sscanf(value, "%g/%g", &num, &den); n == 2 && den > 0 && num > 0 {
			return round(num / den)
		}
	}
	return fallback
}

func videoStream(probe json.RawMessage) (probedVideo, error) {
	var p struct {
		Streams []struct {
			CodecType string `json:"codec_type"`
			probedVideo
		} `json:"streams"`
	}
	if err := json.Unmarshal(probe, &p); err != nil {
		return probedVideo{}, err
	}
	for _, s := range p.Streams {
		if s.CodecType == "video" {
			return s.probedVideo, nil
		}
	}
	return probedVideo{}, errors.New("encoded output has no video stream")
}

func concatFiles(dest string, parts ...string) error {
	out, err := os.Create(dest)
	if err != nil {
		return err
	}
	defer out.Close()
	for _, part := range parts {
		data, err := os.ReadFile(part)
		if err != nil {
			return err
		}
		if _, err := out.Write(data); err != nil {
			return err
		}
	}
	return out.Sync()
}

// uploader pushes segments to the bucket while ffmpeg is still encoding. A
// segment is complete once a later one exists; after ffmpeg exits all are.
type uploader struct {
	r       *Runner
	prefix  string
	dir     string
	onError func()

	mu       sync.Mutex
	uploaded map[string]int64
	firstErr error
	sweepMu  sync.Mutex
}

func newUploader(r *Runner, prefix, dir string, onError func()) *uploader {
	return &uploader{r: r, prefix: prefix, dir: dir, onError: onError, uploaded: map[string]int64{}}
}

// watch polls for finished segments until the returned stop function is called.
func (u *uploader) watch(ctx context.Context) (stop func()) {
	interval := u.r.PollInterval
	if interval <= 0 {
		interval = 500 * time.Millisecond
	}
	done := make(chan struct{})
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ctx.Done():
				return
			case <-ticker.C:
				if err := u.sweep(ctx, false); err != nil {
					return
				}
			}
		}
	}()
	return func() {
		close(done)
		<-finished
	}
}

// sweep uploads every complete segment not yet uploaded. With final set, ffmpeg
// has exited and the last segment is complete too.
func (u *uploader) sweep(ctx context.Context, final bool) error {
	u.sweepMu.Lock()
	defer u.sweepMu.Unlock()
	if err := u.err(); err != nil {
		return err
	}
	entries, err := os.ReadDir(u.dir)
	if err != nil {
		return u.fail(failure.Transient(failure.EncodeFailed, err, "read work directory"))
	}
	var segments []string
	for _, entry := range entries {
		if segmentName.MatchString(entry.Name()) {
			segments = append(segments, entry.Name())
		}
	}
	sort.Strings(segments)
	if !final && len(segments) > 0 {
		segments = segments[:len(segments)-1] // ffmpeg may still be writing the newest
	}

	var pending []string
	u.mu.Lock()
	for _, name := range segments {
		if _, ok := u.uploaded[name]; !ok {
			pending = append(pending, name)
		}
	}
	u.mu.Unlock()

	concurrency := u.r.UploadConcurrency
	if concurrency <= 0 {
		concurrency = 4
	}
	sem := make(chan struct{}, concurrency)
	var wg sync.WaitGroup
	for _, name := range pending {
		sem <- struct{}{}
		wg.Add(1)
		go func(name string, keep bool) {
			defer wg.Done()
			defer func() { <-sem }()
			path := filepath.Join(u.dir, name)
			info, err := os.Stat(path)
			if err != nil {
				u.fail(failure.Transient(failure.EncodeFailed, err, "stat %s", name))
				return
			}
			if err := u.r.Store.PutFile(ctx, u.prefix+name, path); err != nil {
				u.fail(failure.Transient(failure.UploadFailed, err, "upload %s", name))
				return
			}
			u.mu.Lock()
			u.uploaded[name] = info.Size()
			u.mu.Unlock()
			// Free scratch space. The first segment stays for the output probe.
			if !keep {
				_ = os.Remove(path)
			}
		}(name, name == firstSegment)
	}
	wg.Wait()
	return u.err()
}

func (u *uploader) fail(err error) error {
	u.mu.Lock()
	if u.firstErr == nil {
		u.firstErr = err
		u.onError()
	}
	u.mu.Unlock()
	return err
}

func (u *uploader) err() error {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.firstErr
}

func (u *uploader) sizes() map[string]int64 {
	u.mu.Lock()
	defer u.mu.Unlock()
	out := make(map[string]int64, len(u.uploaded))
	for k, v := range u.uploaded {
		out[k] = v
	}
	return out
}
