package stages

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

type assetsPayload struct {
	basePayload
	// Width and Height are the upright display size of the source.
	Width        int           `json:"width"`
	Height       int           `json:"height"`
	Filters      media.Filters `json:"filters"`
	OutputPrefix string        `json:"output_prefix"`
	Source       struct {
		SHA256 string `json:"sha256"`
	} `json:"source"`
}

// Asset is an uploaded file the engine records as an artifact.
type Asset struct {
	Kind     string         `json:"kind"`
	Path     string         `json:"path"` // below the run prefix
	Bytes    int64          `json:"bytes"`
	Metadata map[string]any `json:"metadata,omitempty"`
}

// assets writes the poster and the thumbnail sprite with its WebVTT index. Paths
// are fixed, so a retry overwrites the same objects.
func (r *Runner) assets(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	var p assetsPayload
	if err := decode(item, &p); err != nil {
		return nil, err
	}
	if p.Width <= 0 || p.Height <= 0 || p.OutputPrefix == "" {
		return nil, failure.Permanent(failure.UnsupportedStage, "assets payload is missing the video size or output prefix")
	}
	src, _, err := r.ensureSource(ctx, p.basePayload, p.Source.SHA256, nil)
	if err != nil {
		return nil, err
	}
	probe, err := r.Tools.Probe(ctx, src.Path)
	if err != nil {
		return nil, err
	}
	summary := media.Summarize(probe)
	dir, cleanup, err := r.workDir(item)
	if err != nil {
		return nil, err
	}
	defer cleanup()

	started := time.Now()
	spec := media.EncodeSpec{
		Source: src.Path, Rung: media.Rung{Width: p.Width, Height: p.Height},
		Filters: p.Filters, UntaggedHD: summary.UntaggedHD,
	}
	if err := r.Tools.Poster(ctx, spec, summary.Duration, filepath.Join(dir, "poster.jpg")); err != nil {
		return nil, err
	}
	report(30)
	sprite := media.PlanSprite(summary.Duration, spec.Rung)
	if err := r.Tools.WriteSprite(ctx, spec, sprite, summary.Duration, filepath.Join(dir, "sprite.jpg")); err != nil {
		return nil, err
	}
	report(90)
	if err := os.WriteFile(filepath.Join(dir, "sprite.vtt"), []byte(sprite.VTT("sprite.jpg", summary.Duration)), 0o600); err != nil {
		return nil, failure.Transient(failure.DiskPressure, err, "write sprite.vtt")
	}

	assets := []Asset{
		{Kind: "poster", Path: "poster.jpg"},
		{Kind: "sprite", Path: "thumbs/sprite.jpg", Metadata: map[string]any{
			"interval_seconds": sprite.Interval, "tiles": sprite.Tiles,
			"tile_width": sprite.TileWidth, "tile_height": sprite.TileHeight,
		}},
		{Kind: "sprite_vtt", Path: "thumbs/sprite.vtt"},
	}
	for i := range assets {
		file := filepath.Join(dir, filepath.Base(assets[i].Path))
		info, err := os.Stat(file)
		if err != nil {
			return nil, failure.Transient(failure.EncodeFailed, err, "ffmpeg wrote no %s", filepath.Base(file))
		}
		assets[i].Bytes = info.Size()
		if err := r.Store.PutFile(ctx, p.OutputPrefix+assets[i].Path, file); err != nil {
			return nil, failure.Transient(failure.UploadFailed, err, "upload %s", assets[i].Path)
		}
	}
	report(100)
	return map[string]any{
		"assets":  assets,
		"metrics": map[string]any{"assets_seconds": round(time.Since(started).Seconds()), "tiles": sprite.Tiles},
	}, nil
}

// workDir makes an empty scratch directory for one attempt at an item.
func (r *Runner) workDir(item *protocol.WorkItem) (string, func(), error) {
	dir := filepath.Join(r.ScratchDir, "work", fmt.Sprintf("%d-%d", item.ID, item.Attempt))
	if err := os.RemoveAll(dir); err != nil {
		return "", nil, failure.Transient(failure.DiskPressure, err, "clear work directory")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", nil, failure.Transient(failure.DiskPressure, err, "create work directory")
	}
	return dir, func() { _ = os.RemoveAll(dir) }, nil
}
