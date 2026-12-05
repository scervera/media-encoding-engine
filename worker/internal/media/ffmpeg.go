package media

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// Tools locates ffmpeg and ffprobe.
type Tools struct {
	FFmpeg  string
	FFprobe string
}

// Probe runs ffprobe and returns its JSON (format and streams).
func (t Tools) Probe(ctx context.Context, file string) (json.RawMessage, error) {
	abs, err := filepath.Abs(file)
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, t.FFprobe, "-v", "error", "-protocol_whitelist", "file",
		"-print_format", "json", "-show_format", "-show_streams", "file:"+abs)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, failure.Permanent(failure.InvalidMedia, "ffprobe could not read the source: %s", tail(stderr.String(), 400))
	}
	var check struct {
		Streams []json.RawMessage `json:"streams"`
	}
	if err := json.Unmarshal(out, &check); err != nil || len(check.Streams) == 0 {
		return nil, failure.Permanent(failure.InvalidMedia, "the source has no readable streams")
	}
	return json.RawMessage(out), nil
}

// ProbeSummary is the part of ffprobe output the worker itself uses.
type ProbeSummary struct {
	Duration float64
	// Start is the file's first timestamp. ffmpeg subtracts it from every frame.
	Start float64
	// VideoCodec is empty when there is no video.
	VideoCodec string
	// UntaggedHD is true for HD video that does not say which YUV matrix it uses.
	UntaggedHD bool
}

// Summarize extracts what the worker needs from ffprobe JSON.
func Summarize(probe json.RawMessage) ProbeSummary {
	var p struct {
		Format struct {
			Duration  string `json:"duration"`
			StartTime string `json:"start_time"`
		} `json:"format"`
		Streams []struct {
			Duration   string `json:"duration"`
			CodecType  string `json:"codec_type"`
			CodecName  string `json:"codec_name"`
			Width      int    `json:"width"`
			Height     int    `json:"height"`
			ColorSpace string `json:"color_space"`
		} `json:"streams"`
	}
	_ = json.Unmarshal(probe, &p)
	d, _ := strconv.ParseFloat(p.Format.Duration, 64)
	if d == 0 {
		for _, s := range p.Streams {
			if v, _ := strconv.ParseFloat(s.Duration, 64); v > d {
				d = v
			}
		}
	}
	summary := ProbeSummary{Duration: d}
	summary.Start, _ = strconv.ParseFloat(p.Format.StartTime, 64)
	for _, s := range p.Streams {
		if s.CodecType == "video" {
			summary.VideoCodec = s.CodecName
			untagged := s.ColorSpace == "" || s.ColorSpace == "unknown"
			summary.UntaggedHD = untagged && min(s.Width, s.Height) > 576
			break
		}
	}
	return summary
}

// LoudnessMeasurement is loudnorm's first-pass output.
type LoudnessMeasurement struct {
	InputI       string `json:"input_i"`
	InputTP      string `json:"input_tp"`
	InputLRA     string `json:"input_lra"`
	InputThresh  string `json:"input_thresh"`
	TargetOffset string `json:"target_offset"`
}

// Silent reports whether the measurement found no audible signal, in which case
// the second pass is skipped (loudnorm cannot normalize silence).
func (m LoudnessMeasurement) Silent() bool {
	v, err := strconv.ParseFloat(m.InputI, 64)
	return err != nil || math.IsInf(v, 0) || v < -70
}

// MeasureLoudness runs loudnorm's analysis pass over the first audio stream.
func (t Tools) MeasureLoudness(ctx context.Context, file string, target Loudness) (LoudnessMeasurement, error) {
	abs, _ := filepath.Abs(file)
	filter := fmt.Sprintf("loudnorm=I=%g:TP=%g:LRA=%g:print_format=json", target.I, target.TP, target.LRA)
	cmd := exec.CommandContext(ctx, t.FFmpeg, "-hide_banner", "-nostdin", "-nostats", "-protocol_whitelist", "file",
		"-i", "file:"+abs, "-map", "0:a:0", "-vn", "-af", filter, "-f", "null", "-")
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return LoudnessMeasurement{}, ctx.Err()
		}
		return LoudnessMeasurement{}, failure.Permanent(failure.InvalidMedia, "loudness analysis failed: %s", tail(stderr.String(), 400))
	}
	return parseLoudnorm(stderr.String())
}

func parseLoudnorm(output string) (LoudnessMeasurement, error) {
	start := strings.LastIndex(output, "{")
	end := strings.LastIndex(output, "}")
	if start < 0 || end < start {
		return LoudnessMeasurement{}, errors.New("loudnorm printed no measurement")
	}
	var m LoudnessMeasurement
	if err := json.Unmarshal([]byte(output[start:end+1]), &m); err != nil {
		return LoudnessMeasurement{}, fmt.Errorf("parse loudnorm measurement: %w", err)
	}
	return m, nil
}

// LoudnormFilter is the second-pass filter for a measurement, or "" when the
// source is silent.
func LoudnormFilter(target Loudness, m LoudnessMeasurement) string {
	if target.Disabled || m.Silent() {
		return ""
	}
	return fmt.Sprintf("loudnorm=I=%g:TP=%g:LRA=%g:measured_I=%s:measured_TP=%s:measured_LRA=%s:measured_thresh=%s:offset=%s:linear=true",
		target.I, target.TP, target.LRA, m.InputI, m.InputTP, m.InputLRA, m.InputThresh, m.TargetOffset)
}

// TonemapChain converts PQ or HLG to SDR BT.709. It needs zscale (libzimg).
const TonemapChain = "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv"

// VideoFilters builds the -vf chain: deinterlace, tone-map, constant frame
// rate, scale to the rung, square pixels, 8-bit 4:2:0. Rotation is applied by
// ffmpeg's autorotate on decode; the plan's width and height are already the
// upright display size.
func VideoFilters(spec EncodeSpec) string {
	chain := normalize(spec)
	if spec.FrameRate > 0 {
		chain = append(chain, fmt.Sprintf("fps=%d", spec.FrameRate))
	}
	chain = append(chain,
		fmt.Sprintf("scale=%d:%d:flags=bicubic", spec.Rung.Width, spec.Rung.Height),
		"setsar=1",
		"format=yuv420p",
	)
	return strings.Join(chain, ",")
}

// normalize turns any source into progressive SDR BT.709 frames.
func normalize(spec EncodeSpec) []string {
	var chain []string
	if spec.Filters.Deinterlace {
		chain = append(chain, "yadif=mode=send_frame:parity=auto:deint=interlaced")
	}
	if spec.Filters.TonemapHDR {
		chain = append(chain, TonemapChain)
	}
	if spec.UntaggedHD && !spec.Filters.TonemapHDR {
		// Output is tagged BT.709. ffmpeg takes untagged video for BT.601 and would
		// convert it, but untagged HD is BT.709 already: label it, don't convert.
		chain = append(chain, "setparams=colorspace=bt709")
	}
	return chain
}

// timestampOffset is added to every output timestamp. Encoders reorder frames
// by different amounts (x264 two, VideoToolbox none or one), and ffmpeg shifts a
// whole output to keep its first decode time from going negative. Without the
// offset, rungs from different encoders start up to 45 ms apart and a player
// switching between them jumps (docs/decisions/0006-videotoolbox-encode.md).
const timestampOffset = "0.2"

// EncodeArgs is one rung's encode to CMAF HLS. ffmpeg runs with its working
// directory set to OutDir, so output names are relative.
func EncodeArgs(spec EncodeSpec) []string {
	segment := spec.SegmentSeconds
	if segment <= 0 {
		segment = 6
	}
	abs, _ := filepath.Abs(spec.Source)
	args := []string{
		"-hide_banner", "-nostdin", "-y", "-nostats", "-loglevel", "error", "-progress", "pipe:1",
	}
	if spec.Encoder == VideoToolbox {
		// Decodes in hardware when the codec allows and in software otherwise;
		// frames come back to memory, so the same filters apply either way.
		args = append(args, "-hwaccel", "videotoolbox")
	}
	args = append(args, "-protocol_whitelist", "file", "-i", "file:"+abs)
	if !spec.Rung.AudioOnly() {
		args = append(args, "-map", "0:v:0")
	}
	if spec.HasAudio {
		args = append(args, "-map", "0:a:0")
	}
	args = append(args, "-map_metadata", "-1", "-map_chapters", "-1")
	switch {
	case spec.Rung.AudioOnly():
	case spec.Encoder == Copy:
		args = append(args, "-c:v", "copy")
	default:
		args = append(args, "-vf", VideoFilters(spec))
		if spec.Encoder == VideoToolbox {
			args = append(args, videoToolboxArgs(spec, segment)...)
		} else {
			args = append(args, x264Args(spec)...)
		}
		args = append(args, "-force_key_frames", forcedKeyframes(spec.SegmentCuts, segment),
			"-color_range", "tv", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709")
	}
	if spec.HasAudio {
		if spec.Loudnorm != "" {
			args = append(args, "-af", spec.Loudnorm)
		}
		args = append(args, "-c:a", "aac", "-ar", "48000", "-ac", "2", "-b:a", fmt.Sprintf("%dk", spec.Rung.AudioK))
	}
	return append(args,
		"-output_ts_offset", timestampOffset,
		"-f", "hls", "-hls_time", strconv.Itoa(segment), "-hls_playlist_type", "vod",
		"-hls_segment_type", "fmp4", "-hls_flags", "independent_segments",
		"-hls_fmp4_init_filename", "init.mp4", "-start_number", "1",
		"-hls_segment_filename", "seg_%05d.m4s", "index.m3u8",
	)
}

func forcedKeyframes(cuts []float64, segment int) string {
	if cuts == nil {
		return fmt.Sprintf("expr:gte(t,n_forced*%d)", segment)
	}
	times := []string{"0"}
	for _, cut := range cuts {
		times = append(times, strconv.FormatFloat(cut, 'f', 6, 64))
	}
	return strings.Join(times, ",")
}

func x264Args(spec EncodeSpec) []string {
	return []string{
		"-c:v", "libx264", "-preset", "veryfast", "-profile:v", "high", "-pix_fmt", "yuv420p",
		"-crf", strconv.Itoa(spec.Rung.CRF),
		"-maxrate", fmt.Sprintf("%dk", spec.Rung.MaxrateK),
		"-bufsize", fmt.Sprintf("%dk", spec.Rung.BufsizeK),
		"-sc_threshold", "0",
	}
}

// videoToolboxArgs uses a target and a maximum bitrate: hardware H.264 has no
// CRF mode. -g must be longer than a segment. ffmpeg's default (12 frames) wastes
// bits on keyframes, and a GOP of exactly one segment adds a second keyframe just
// before the forced one when B-frames are on.
func videoToolboxArgs(spec EncodeSpec, segment int) []string {
	frameRate := spec.FrameRate
	if frameRate <= 0 {
		frameRate = 30
	}
	return []string{
		"-c:v", string(VideoToolbox), "-allow_sw", "0", "-profile:v", "high", "-pix_fmt", "yuv420p",
		"-b:v", fmt.Sprintf("%dk", spec.Rung.VTTargetK),
		"-maxrate", fmt.Sprintf("%dk", spec.Rung.VTMaxK),
		"-bufsize", fmt.Sprintf("%dk", spec.Rung.VTMaxK*2),
		"-g", strconv.Itoa(3 * segment * frameRate), "-bf", "2",
	}
}

// HasVideoToolbox reports whether this host can really encode H.264 in hardware,
// by encoding a few frames. The encoder being compiled in is not enough: it can
// be missing in a VM or unavailable to a background user.
func (t Tools) HasVideoToolbox(ctx context.Context) bool {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, t.FFmpeg, "-hide_banner", "-nostdin", "-loglevel", "error",
		"-f", "lavfi", "-i", "color=size=640x360:rate=30:duration=0.5", "-pix_fmt", "yuv420p",
		"-c:v", string(VideoToolbox), "-allow_sw", "0", "-b:v", "800k", "-f", "null", "-").Run() == nil
}

// Progress is a parsed -progress block.
type Progress struct {
	OutTimeSeconds float64
	Speed          float64
	Done           bool
}

// ReadProgress parses ffmpeg's -progress key=value stream and calls fn after
// each block.
func ReadProgress(r io.Reader, fn func(Progress)) {
	scanner := bufio.NewScanner(r)
	var current Progress
	for scanner.Scan() {
		key, value, ok := strings.Cut(scanner.Text(), "=")
		if !ok {
			continue
		}
		switch key {
		case "out_time_us", "out_time_ms": // both are microseconds in ffmpeg
			if v, err := strconv.ParseInt(value, 10, 64); err == nil && v >= 0 {
				current.OutTimeSeconds = float64(v) / 1e6
			}
		case "speed":
			current.Speed, _ = strconv.ParseFloat(strings.TrimSuffix(strings.TrimSpace(value), "x"), 64)
		case "progress":
			current.Done = value == "end"
			fn(current)
		}
	}
}

// Encode runs ffmpeg for one rung, calling progress as it goes.
func (t Tools) Encode(ctx context.Context, spec EncodeSpec, progress func(Progress)) error {
	cmd := exec.CommandContext(ctx, t.FFmpeg, EncodeArgs(spec)...)
	cmd.Dir = spec.OutDir
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return failure.Permanent(failure.EncodeFailed, "start ffmpeg: %v", err)
	}
	ReadProgress(stdout, progress)
	if err := cmd.Wait(); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		message := tail(stderr.String(), 600)
		if hdrUnsupported.MatchString(message) {
			return failure.Permanent(failure.InvalidMedia, "HDR tone mapping is not available in this ffmpeg build: %s", message)
		}
		return failure.Transient(failure.EncodeFailed, err, "ffmpeg failed: %s", message)
	}
	return nil
}

var hdrUnsupported = regexp.MustCompile(`No such filter: '(zscale|tonemap)'`)

func tail(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) <= n {
		return s
	}
	return "..." + s[len(s)-n:]
}
