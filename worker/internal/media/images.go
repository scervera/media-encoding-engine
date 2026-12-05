package media

import (
	"bytes"
	"context"
	"fmt"
	"math"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

const (
	posterMaxHeight = 720
	tileHeight      = 90
	spriteColumns   = 10
	maxTiles        = 200
	minTileSeconds  = 2
	// Above this length, thumbnails decode keyframes only. That is many times faster,
	// and a keyframe is near enough to each tile's time.
	keyframesOnlySeconds = 600
)

// jpeg scales to height and converts to what JPEG viewers expect: full-range BT.601.
func jpeg(width, height int) string {
	return fmt.Sprintf("scale=%d:%d:flags=bicubic:out_color_matrix=bt601:out_range=pc,setsar=1,format=yuvj420p", width, height)
}

// widthFor is the even width that keeps a source's shape at height.
func widthFor(height int, source Rung) int {
	return max(2, int(math.Round(float64(height)*float64(source.Width)/float64(source.Height)/2))*2)
}

// Poster writes a representative frame from near the start of the video.
// spec.Rung holds the source's upright display size.
func (t Tools) Poster(ctx context.Context, spec EncodeSpec, duration float64, out string) error {
	height := min(spec.Rung.Height, posterMaxHeight) / 2 * 2
	chain := append(normalize(spec), jpeg(widthFor(height, spec.Rung), height), "thumbnail=60")
	return t.image(ctx, spec.Source, []string{"-ss", fmt.Sprintf("%.3f", duration/10)}, chain, out)
}

// Sprite is a sheet of small frames taken at a steady interval.
type Sprite struct {
	Interval              float64
	Tiles                 int
	TileWidth, TileHeight int
}

// PlanSprite picks the interval so a sheet never holds more than maxTiles.
func PlanSprite(duration float64, source Rung) Sprite {
	interval := math.Max(minTileSeconds, math.Ceil(duration/maxTiles))
	// Rounded, as ffmpeg's fps filter does: a few milliseconds past the last full
	// interval must not add an empty tile.
	return Sprite{
		Interval: interval, Tiles: max(1, int(math.Round(duration/interval))), TileHeight: tileHeight,
		TileWidth: widthFor(tileHeight, source),
	}
}

// WriteSprite renders the sheet.
func (t Tools) WriteSprite(ctx context.Context, spec EncodeSpec, s Sprite, duration float64, out string) error {
	var input []string
	if duration > keyframesOnlySeconds {
		input = []string{"-skip_frame", "nokey"}
	}
	rows := (s.Tiles + spriteColumns - 1) / spriteColumns
	// fps runs first so only the frames that end up on the sheet are processed. Tiles
	// are too small to need deinterlacing, which also needs neighbouring frames.
	spec.Filters.Deinterlace = false
	chain := append([]string{fmt.Sprintf("fps=1/%g", s.Interval)}, normalize(spec)...)
	chain = append(chain, jpeg(s.TileWidth, s.TileHeight),
		fmt.Sprintf("tile=%dx%d", min(s.Tiles, spriteColumns), rows))
	return t.image(ctx, spec.Source, input, chain, out)
}

// VTT is the sprite's index: which part of the sheet to show at each time.
func (s Sprite) VTT(image string, duration float64) string {
	var b strings.Builder
	b.WriteString("WEBVTT\n")
	for i := range s.Tiles {
		from, to := float64(i)*s.Interval, float64(i+1)*s.Interval
		if i == s.Tiles-1 {
			to = duration
		}
		fmt.Fprintf(&b, "\n%s --> %s\n%s#xywh=%d,%d,%d,%d\n", vttTime(from), vttTime(to), image,
			i%spriteColumns*s.TileWidth, i/spriteColumns*s.TileHeight, s.TileWidth, s.TileHeight)
	}
	return b.String()
}

func vttTime(seconds float64) string {
	ms := int64(math.Round(seconds * 1000))
	return fmt.Sprintf("%02d:%02d:%02d.%03d", ms/3600000, ms/60000%60, ms/1000%60, ms%1000)
}

func (t Tools) image(ctx context.Context, source string, input, chain []string, out string) error {
	abs, _ := filepath.Abs(source)
	args := append([]string{"-hide_banner", "-nostdin", "-y", "-loglevel", "error"}, input...)
	args = append(args, "-protocol_whitelist", "file", "-i", "file:"+abs, "-map", "0:v:0", "-an",
		"-vf", strings.Join(chain, ","), "-frames:v", "1", "-q:v", "3", "-f", "image2", "-update", "1", out)
	cmd := exec.CommandContext(ctx, t.FFmpeg, args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return failure.Transient(failure.EncodeFailed, err, "ffmpeg failed to write %s: %s", filepath.Base(out), tail(stderr.String(), 400))
	}
	return nil
}

// Frame writes the picture offset seconds into a clip of encoded output.
func (t Tools) Frame(ctx context.Context, clip string, offset float64, height int, out string) error {
	// -2 keeps the shape with an even width.
	return t.image(ctx, clip, []string{"-ss", fmt.Sprintf("%.3f", offset)}, []string{jpeg(-2, height)}, out)
}
