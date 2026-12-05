package media

import (
	"bytes"
	"context"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// Keyframes lists the first video stream's keyframe times, counted from start
// (the file's first timestamp). It reads the whole file but decodes nothing.
func (t Tools) Keyframes(ctx context.Context, file string, start float64) ([]float64, error) {
	abs, err := filepath.Abs(file)
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, t.FFprobe, "-v", "error", "-protocol_whitelist", "file",
		"-select_streams", "v:0", "-show_entries", "packet=pts_time,flags", "-of", "csv=p=0", "file:"+abs)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, failure.Permanent(failure.InvalidMedia, "ffprobe could not list keyframes: %s", tail(stderr.String(), 400))
	}
	var times []float64
	for line := range strings.Lines(string(out)) {
		pts, flags, _ := strings.Cut(strings.TrimSpace(line), ",")
		if !strings.HasPrefix(flags, "K") {
			continue
		}
		if v, err := strconv.ParseFloat(pts, 64); err == nil {
			times = append(times, v-start)
		}
	}
	slices.Sort(times)
	return times, nil
}

// SegmentCuts returns where ffmpeg's HLS muxer will cut a stream copied as it is:
// at the first keyframe at or after each multiple of segment. ok is false when the
// keyframes are too far apart, or the video starts late, for the copy to be usable.
// A video of one segment has no cuts: an empty list, which is not the same as nil.
func SegmentCuts(keyframes []float64, duration, segment float64) (cuts []float64, ok bool) {
	const frame = 0.05
	if len(keyframes) == 0 || keyframes[0] > frame {
		return nil, false
	}
	cuts = []float64{}
	next := segment
	for i, at := range keyframes {
		end := duration
		if i+1 < len(keyframes) {
			end = keyframes[i+1]
		}
		if end-at > segment+frame {
			return nil, false
		}
		if at-keyframes[0] >= next-1e-5 {
			cuts = append(cuts, at)
			next += segment
		}
	}
	return cuts, true
}
