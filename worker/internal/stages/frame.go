package stages

import (
	"context"
	"os"
	"path"
	"path/filepath"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

type framePayload struct {
	Time         float64 `json:"time"`
	Height       int     `json:"height"`
	OutputPrefix string  `json:"output_prefix"`
	// PlaylistPath is the rung to take the frame from, Path the image. Both are below
	// the output prefix.
	PlaylistPath string `json:"playlist_path"`
	Path         string `json:"path"`
}

// frame writes the picture at one moment of a published video. A viewer is waiting, so
// it reads only the segment that holds the moment.
func (r *Runner) frame(ctx context.Context, item *protocol.WorkItem) (any, error) {
	var p framePayload
	if err := decode(item, &p); err != nil {
		return nil, err
	}
	if p.Height <= 0 || p.OutputPrefix == "" || p.PlaylistPath == "" || p.Path == "" {
		return nil, failure.Permanent(failure.UnsupportedStage, "frame payload is incomplete")
	}
	started := time.Now()
	get := func(name string) ([]byte, error) {
		data, err := r.Store.Get(ctx, p.OutputPrefix+path.Join(path.Dir(p.PlaylistPath), name))
		if err != nil {
			return nil, failure.Transient(failure.SourceUnreachable, err, "read %s", name)
		}
		return data, nil
	}
	text, err := get(path.Base(p.PlaylistPath))
	if err != nil {
		return nil, err
	}
	playlist, err := media.ParsePlaylist(string(text))
	if err != nil || len(playlist.Segments) == 0 {
		return nil, failure.Permanent(failure.InvalidMedia, "unreadable playlist %s", p.PlaylistPath)
	}
	segment, offset := playlist.At(p.Time)

	dir, cleanup, err := r.workDir(item)
	if err != nil {
		return nil, err
	}
	defer cleanup()
	clip := filepath.Join(dir, "clip.mp4")
	var data []byte
	for _, name := range []string{"init.mp4", segment.URI} {
		part, err := get(name)
		if err != nil {
			return nil, err
		}
		data = append(data, part...)
	}
	if err := os.WriteFile(clip, data, 0o600); err != nil {
		return nil, failure.Transient(failure.DiskPressure, err, "write segment")
	}
	image := filepath.Join(dir, "frame.jpg")
	if err := r.Tools.Frame(ctx, clip, offset, p.Height, image); err != nil {
		return nil, err
	}
	info, err := os.Stat(image)
	if err != nil {
		return nil, failure.Transient(failure.EncodeFailed, err, "ffmpeg wrote no frame")
	}
	if err := r.Store.PutFile(ctx, p.OutputPrefix+p.Path, image); err != nil {
		return nil, failure.Transient(failure.UploadFailed, err, "upload %s", p.Path)
	}
	return map[string]any{
		"assets":  []Asset{{Kind: "frame", Path: p.Path, Bytes: info.Size()}},
		"metrics": map[string]any{"frame_seconds": round(time.Since(started).Seconds())},
	}, nil
}
