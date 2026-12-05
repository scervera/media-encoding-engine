package media

import (
	"slices"
	"strings"
	"testing"
)

func spec() EncodeSpec {
	return EncodeSpec{
		Source: "/scratch/sources/run_1/source", OutDir: "/scratch/work/1-1",
		Rung:      Rung{Name: "360p", Width: 640, Height: 360, CRF: 24, MaxrateK: 800, BufsizeK: 1600, AudioK: 64},
		FrameRate: 30, SegmentSeconds: 6, HasAudio: true,
		Loudnorm: "loudnorm=I=-16",
	}
}

func valueAfter(args []string, flag string) string {
	i := slices.Index(args, flag)
	if i < 0 || i+1 >= len(args) {
		return ""
	}
	return args[i+1]
}

func TestX264ArgsFollowTheSpec(t *testing.T) {
	args := EncodeArgs(spec())
	want := map[string]string{
		"-c:v": "libx264", "-preset": "veryfast", "-profile:v": "high", "-pix_fmt": "yuv420p", "-crf": "24",
		"-maxrate": "800k", "-bufsize": "1600k", "-force_key_frames": "expr:gte(t,n_forced*6)", "-sc_threshold": "0",
		"-c:a": "aac", "-ar": "48000", "-ac": "2", "-b:a": "64k", "-af": "loudnorm=I=-16",
		"-f": "hls", "-hls_time": "6", "-hls_playlist_type": "vod", "-hls_segment_type": "fmp4",
		"-hls_flags": "independent_segments", "-hls_fmp4_init_filename": "init.mp4", "-start_number": "1",
		"-hls_segment_filename": "seg_%05d.m4s", "-protocol_whitelist": "file", "-i": "file:/scratch/sources/run_1/source",
	}
	for flag, value := range want {
		if got := valueAfter(args, flag); got != value {
			t.Errorf("%s = %q, want %q", flag, got, value)
		}
	}
	if args[len(args)-1] != "index.m3u8" {
		t.Errorf("playlist should be the last argument: %v", args)
	}
	if !slices.Contains(args, "0:a:0") {
		t.Error("audio should be mapped")
	}
}

func TestX264ArgsWithoutAudio(t *testing.T) {
	s := spec()
	s.HasAudio = false
	args := EncodeArgs(s)
	for _, flag := range []string{"-c:a", "-af", "-b:a"} {
		if slices.Contains(args, flag) {
			t.Errorf("video-only output should not set %s", flag)
		}
	}
	if slices.Contains(args, "0:a:0") {
		t.Error("video-only output should not map audio")
	}
}

func TestVideoToolboxArgs(t *testing.T) {
	s := spec()
	s.Encoder = VideoToolbox
	s.Rung.VTTargetK, s.Rung.VTMaxK = 800, 1200
	args := EncodeArgs(s)
	want := map[string]string{
		"-hwaccel": "videotoolbox", "-c:v": "h264_videotoolbox", "-allow_sw": "0", "-profile:v": "high",
		"-b:v": "800k", "-maxrate": "1200k", "-bufsize": "2400k", "-g": "540",
		"-force_key_frames": "expr:gte(t,n_forced*6)",
	}
	for flag, value := range want {
		if got := valueAfter(args, flag); got != value {
			t.Errorf("%s = %q, want %q", flag, got, value)
		}
	}
	if slices.Contains(args, "-crf") || slices.Contains(args, "-preset") {
		t.Errorf("x264 options leaked into the hardware encode: %v", args)
	}
	if slices.Index(args, "-hwaccel") > slices.Index(args, "-i") {
		t.Error("-hwaccel is an input option and must come before -i")
	}
	if slices.Contains(EncodeArgs(spec()), "-hwaccel") {
		t.Error("software encodes must not ask for hardware decode")
	}
}

func TestVideoFilters(t *testing.T) {
	s := spec()
	if got := VideoFilters(s); got != "fps=30,scale=640:360:flags=bicubic,setsar=1,format=yuv420p" {
		t.Errorf("plain chain: %s", got)
	}
	s.Filters = Filters{Deinterlace: true, TonemapHDR: true}
	got := VideoFilters(s)
	if !strings.HasPrefix(got, "yadif=") || !strings.Contains(got, "tonemap=tonemap=hable") ||
		strings.Index(got, "yadif") > strings.Index(got, "zscale") || strings.Index(got, "tonemap") > strings.Index(got, "fps=") {
		t.Errorf("deinterlace, then tone-map, then fps and scale: %s", got)
	}
}

func TestLoudnorm(t *testing.T) {
	output := `[Parsed_loudnorm_0 @ 0x1] 
{
	"input_i" : "-27.61",
	"input_tp" : "-4.47",
	"input_lra" : "18.06",
	"input_thresh" : "-39.20",
	"output_i" : "-16.58",
	"target_offset" : "0.58"
}`
	m, err := parseLoudnorm(output)
	if err != nil {
		t.Fatal(err)
	}
	target := Loudness{}.WithDefaults()
	got := LoudnormFilter(target, m)
	want := "loudnorm=I=-16:TP=-1.5:LRA=11:measured_I=-27.61:measured_TP=-4.47:measured_LRA=18.06:measured_thresh=-39.20:offset=0.58:linear=true"
	if got != want {
		t.Errorf("got %s", got)
	}
	if f := LoudnormFilter(target, LoudnessMeasurement{InputI: "-inf"}); f != "" {
		t.Errorf("silence should skip normalization, got %s", f)
	}
	if f := LoudnormFilter(Loudness{Disabled: true}, m); f != "" {
		t.Errorf("disabled should skip normalization, got %s", f)
	}
}

func TestReadProgress(t *testing.T) {
	stream := "frame=10\nout_time_us=2000000\nspeed=3.5x\nprogress=continue\nout_time_us=4000000\nspeed= 4x\nprogress=end\n"
	var got []Progress
	ReadProgress(strings.NewReader(stream), func(p Progress) { got = append(got, p) })
	if len(got) != 2 || got[0].OutTimeSeconds != 2 || got[0].Speed != 3.5 || !got[1].Done || got[1].Speed != 4 {
		t.Fatalf("unexpected progress: %+v", got)
	}
}

func TestParsePlaylistAndBandwidth(t *testing.T) {
	text := `#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:1
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-MAP:URI="init.mp4"
#EXTINF:6.000000,
seg_00001.m4s
#EXTINF:2.000000,
seg_00002.m4s
#EXT-X-ENDLIST
`
	p, err := ParsePlaylist(text)
	if err != nil {
		t.Fatal(err)
	}
	if !p.EndList || p.InitURI != "init.mp4" || len(p.Segments) != 2 || p.Segments[1].Duration != 2 {
		t.Fatalf("unexpected playlist: %+v", p)
	}
	peak, average, err := Bandwidth(p.Segments, map[string]int64{"seg_00001.m4s": 600_000, "seg_00002.m4s": 300_000})
	if err != nil {
		t.Fatal(err)
	}
	// 4.8 Mbit over 6 s = 800 kbps; with the last 2 s, 7.2 Mbit over 8 s = 900 kbps. The
	// last segment alone (1200 kbps) is too short to count as a peak.
	if peak != 900_000 || average != 900_000 {
		t.Fatalf("peak %d average %d", peak, average)
	}
	if _, _, err := Bandwidth(p.Segments, map[string]int64{"seg_00001.m4s": 1}); err == nil {
		t.Fatal("a missing segment size should be an error")
	}
	if _, err := ParsePlaylist("not a playlist"); err == nil {
		t.Fatal("expected an error")
	}
}

func TestCodecsFromAvcC(t *testing.T) {
	// size(4) "avcC" version=1 profile=0x64 compat=0x00 level=0x1e ...
	init := append([]byte("....ftypisom....moov"), 0, 0, 0, 0x13)
	init = append(init, []byte("avcC")...)
	init = append(init, 1, 0x64, 0x00, 0x1e, 0xff, 0xe1, 0, 0, 0, 0, 0)
	got, err := Codecs(init)
	if err != nil || got != "avc1.64001e" {
		t.Fatalf("video only: %q %v", got, err)
	}
	got, _ = Codecs(append(init, []byte("....mp4a")...))
	if got != "avc1.64001e,mp4a.40.2" {
		t.Fatalf("with audio: %q", got)
	}
	if _, err := Codecs([]byte("no box here")); err == nil {
		t.Fatal("expected an error without avcC")
	}
}

func TestSegmentCuts(t *testing.T) {
	every := func(step float64, n int) (out []float64) {
		for i := range n {
			out = append(out, float64(i)*step)
		}
		return out
	}
	cuts, ok := SegmentCuts(every(2, 10), 20, 6)
	if !ok || !slices.Equal(cuts, []float64{6, 12, 18}) {
		t.Errorf("2 s keyframes: %v %v", cuts, ok)
	}
	// Keyframes off the 6 s grid: the first at or after each multiple of 6.
	cuts, ok = SegmentCuts(every(5, 5), 24, 6)
	if !ok || !slices.Equal(cuts, []float64{10, 15, 20}) {
		t.Errorf("5 s keyframes: %v %v", cuts, ok)
	}
	if cuts, ok := SegmentCuts([]float64{0}, 6, 6); !ok || cuts == nil || len(cuts) != 0 {
		t.Errorf("a one-segment video can be copied and has no cuts: %v %v", cuts, ok)
	}
	for name, keyframes := range map[string][]float64{"too far apart": every(8, 3), "late start": {1, 3, 5}, "none": nil} {
		if _, ok := SegmentCuts(keyframes, 20, 6); ok {
			t.Errorf("%s should not be copied", name)
		}
	}
}

func TestSpriteIndex(t *testing.T) {
	s := PlanSprite(45*60, Rung{Width: 1920, Height: 1080})
	if s.Interval != 14 || s.Tiles != 193 || s.TileWidth != 160 {
		t.Errorf("unexpected sprite for a sermon: %+v", s)
	}
	if s := PlanSprite(60.02, Rung{Width: 1280, Height: 720}); s.Tiles != 30 {
		t.Errorf("60.02 s has 30 tiles, got %d", s.Tiles)
	}
	vtt := PlanSprite(23, Rung{Width: 1280, Height: 720}).VTT("sprite.jpg", 23)
	if !strings.HasPrefix(vtt, "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nsprite.jpg#xywh=0,0,160,90\n") ||
		!strings.HasSuffix(vtt, "00:00:22.000 --> 00:00:23.000\nsprite.jpg#xywh=160,90,160,90\n") {
		t.Errorf("unexpected index:\n%s", vtt)
	}
}
