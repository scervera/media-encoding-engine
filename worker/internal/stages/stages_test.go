package stages

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image/jpeg"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
	"github.com/scervera/media-encoding-engine/worker/internal/source"
	"github.com/scervera/media-encoding-engine/worker/internal/storage"
	"github.com/scervera/media-encoding-engine/worker/internal/transcribe"
)

// memStore records uploads in order.
type memStore struct {
	mu      sync.Mutex
	objects map[string][]byte
	order   []string
	failOn  string
}

func newMemStore() *memStore { return &memStore{objects: map[string][]byte{}} }

func (m *memStore) PutFile(ctx context.Context, key, file string) error {
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	return m.PutBytes(ctx, key, data)
}

func (m *memStore) PutBytes(_ context.Context, key string, body []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.failOn != "" && strings.HasSuffix(key, m.failOn) {
		return errors.New("simulated upload failure")
	}
	m.objects[key] = append([]byte(nil), body...)
	m.order = append(m.order, key)
	return nil
}

func (m *memStore) Exists(_ context.Context, key string) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	_, ok := m.objects[key]
	return ok, nil
}

func (m *memStore) Get(_ context.Context, key string) ([]byte, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	data, ok := m.objects[key]
	if !ok {
		return nil, errors.New("not found")
	}
	return data, nil
}

var _ storage.Store = (*memStore)(nil)

func requireFFmpeg(t *testing.T) {
	t.Helper()
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s is not installed", tool)
		}
	}
}

func fixtureServer(t *testing.T) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.FileServer(http.Dir("../../../fixtures")))
	t.Cleanup(srv.Close)
	return srv
}

func newRunner(t *testing.T, store storage.Store) *Runner {
	opts := source.Options{AllowInsecure: true, Attempts: 1}
	return &Runner{
		Tools: media.Tools{FFmpeg: "ffmpeg", FFprobe: "ffprobe"}, Store: store, ScratchDir: t.TempDir(),
		Source: opts, HTTP: source.Client(opts), PollInterval: 50 * time.Millisecond,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
}

func workItem(t *testing.T, id int64, stage string, payload map[string]any) *protocol.WorkItem {
	data, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	return &protocol.WorkItem{ID: id, Stage: stage, Attempt: 1, LeaseToken: "lt", Payload: data}
}

type fetched struct {
	Bytes  int64           `json:"bytes"`
	SHA256 string          `json:"sha256"`
	Probe  json.RawMessage `json:"probe"`
}

func runFetch(t *testing.T, r *Runner, url string) fetched {
	t.Helper()
	result, err := r.Run(context.Background(), workItem(t, 1, "fetch", map[string]any{
		"run_id": "run_test", "source_url": url, "timeout_seconds": 60,
	}), func(float64) {})
	if err != nil {
		t.Fatalf("fetch: %v", err)
	}
	data, _ := json.Marshal(result)
	var f fetched
	_ = json.Unmarshal(data, &f)
	return f
}

const prefix = "video-engine/ten_1/vid_1/run_test/hls/"

func encodeItem(url, sha string, rung media.Rung, filters media.Filters, hasAudio bool) map[string]any {
	return map[string]any{
		"run_id": "run_test", "source_url": url, "timeout_seconds": 600,
		"rung": rung, "segment_seconds": 6, "frame_rate": 30, "filters": filters, "has_audio": hasAudio,
		"output_prefix": prefix + rung.Name + "/", "source": map[string]any{"sha256": sha},
	}
}

func rung(name string, width, height int) media.Rung {
	return media.Rung{Name: name, Width: width, Height: height, CRF: 24, MaxrateK: 800, BufsizeK: 1600,
		VTTargetK: 800, VTMaxK: 1200, AudioK: 64}
}

func runEncode(t *testing.T, r *Runner, payload map[string]any) (Rendition, map[string]any) {
	t.Helper()
	var last float64
	result, err := r.Run(context.Background(), workItem(t, 2, "encode", payload), func(p float64) { last = p })
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	if last != 100 {
		t.Errorf("final progress %v, want 100", last)
	}
	out := result.(map[string]any)
	data, _ := json.Marshal(out["rendition"])
	var rendition Rendition
	_ = json.Unmarshal(data, &rendition)
	return rendition, out["metrics"].(map[string]any)
}

func TestFetchThenEncodeOneRung(t *testing.T) {
	requireFFmpeg(t)
	srv := fixtureServer(t)
	store := newMemStore()
	r := newRunner(t, store)
	url := srv.URL + "/h264_1080p.mp4"

	f := runFetch(t, r, url)
	if f.Bytes == 0 || len(f.SHA256) != 64 || !strings.Contains(string(f.Probe), `"codec_type":"video"`) {
		t.Fatalf("unexpected fetch result: bytes=%d sha=%s", f.Bytes, f.SHA256)
	}

	rendition, metrics := runEncode(t, r, encodeItem(url, f.SHA256, rung("360p", 640, 360), media.Filters{}, true))
	if rendition.Width != 640 || rendition.Height != 360 || rendition.FrameRate != 30 || rendition.Codec != "h264" {
		t.Errorf("unexpected rendition: %+v", rendition)
	}
	if !strings.HasPrefix(rendition.Codecs, "avc1.64") || !strings.HasSuffix(rendition.Codecs, ",mp4a.40.2") {
		t.Errorf("CODECS should be High profile H.264 with AAC-LC: %s", rendition.Codecs)
	}
	// 8 s of source with 6 s segments.
	if rendition.SegmentCount != 2 || rendition.PeakBandwidth < rendition.AverageBandwidth || rendition.AverageBandwidth <= 0 {
		t.Errorf("unexpected segments or bandwidth: %+v", rendition)
	}
	if rendition.PlaylistPath != "hls/360p/index.m3u8" || metrics["loudnorm"] != true || metrics["source_cached"] != true {
		t.Errorf("unexpected path or metrics: %s %+v", rendition.PlaylistPath, metrics)
	}

	// Upload order: segments, init, rendition.json, playlist last.
	order := store.order
	if order[len(order)-1] != prefix+"360p/index.m3u8" || order[len(order)-2] != prefix+"360p/rendition.json" {
		t.Errorf("playlist must be uploaded last: %v", order)
	}
	playlist, err := media.ParsePlaylist(string(store.objects[prefix+"360p/index.m3u8"]))
	if err != nil || !playlist.EndList {
		t.Fatalf("bad uploaded playlist: %v", err)
	}
	for _, s := range playlist.Segments {
		if _, ok := store.objects[prefix+"360p/"+s.URI]; !ok {
			t.Errorf("playlist lists %s but it was not uploaded", s.URI)
		}
	}
	if _, ok := store.objects[prefix+"360p/init.mp4"]; !ok {
		t.Error("init.mp4 was not uploaded")
	}

	// The uploaded rung plays: ffprobe reads it back.
	dir := t.TempDir()
	for key, data := range store.objects {
		if strings.HasPrefix(key, prefix+"360p/") {
			_ = os.WriteFile(filepath.Join(dir, strings.TrimPrefix(key, prefix+"360p/")), data, 0o600)
		}
	}
	out, err := exec.Command("ffprobe", "-v", "error", "-show_entries", "stream=codec_name,width,height,sample_rate,channels",
		"-of", "csv=p=0", filepath.Join(dir, "index.m3u8")).CombinedOutput()
	if err != nil || !strings.Contains(string(out), "h264,640,360") || !strings.Contains(string(out), "aac,48000,2") {
		t.Fatalf("uploaded rung does not probe as expected: %s %v", out, err)
	}

	// A retry after the upload finished completes without encoding again.
	uploads := len(store.order)
	_, metrics = runEncode(t, r, encodeItem(url, f.SHA256, rung("360p", 640, 360), media.Filters{}, true))
	if metrics["skipped"] != true || len(store.order) != uploads {
		t.Errorf("expected an idempotent skip, got %+v and %d new uploads", metrics, len(store.order)-uploads)
	}
}

func TestEncodeRefetchesOnAnotherWorkerAndChecksTheHash(t *testing.T) {
	requireFFmpeg(t)
	srv := fixtureServer(t)
	url := srv.URL + "/small_240p.mp4"
	f := runFetch(t, newRunner(t, newMemStore()), url)

	// A different worker (empty scratch) must download the source again.
	other := newRunner(t, newMemStore())
	rendition, metrics := runEncode(t, other, encodeItem(url, f.SHA256, rung("240p", 426, 240), media.Filters{}, true))
	if rendition.Height != 240 || rendition.Width != 426 || metrics["source_cached"] != false {
		t.Errorf("unexpected rendition %+v metrics %+v", rendition, metrics)
	}

	_, err := newRunner(t, newMemStore()).Run(context.Background(),
		workItem(t, 3, "encode", encodeItem(url, strings.Repeat("0", 64), rung("240p", 426, 240), media.Filters{}, true)),
		func(float64) {})
	var fail *failure.Error
	if !errors.As(err, &fail) || fail.Retryable || !strings.Contains(fail.Message, "source changed") {
		t.Fatalf("a changed source should fail permanently, got %v", err)
	}
}

func requireVideoToolbox(t *testing.T) {
	t.Helper()
	requireFFmpeg(t)
	if !(media.Tools{FFmpeg: "ffmpeg"}).HasVideoToolbox(context.Background()) {
		t.Skip("no VideoToolbox hardware encoder here")
	}
}

func TestNormalizations(t *testing.T) {
	requireFFmpeg(t)
	testNormalizations(t, false)
}

func TestNormalizationsWithVideoToolbox(t *testing.T) {
	requireVideoToolbox(t)
	testNormalizations(t, true)
}

func testNormalizations(t *testing.T, videoToolbox bool) {
	srv := fixtureServer(t)
	cases := []struct {
		fixture  string
		rung     media.Rung
		filters  media.Filters
		hasAudio bool
		width    int
		height   int
	}{
		{"no_audio_720p.mp4", rung("360p", 640, 360), media.Filters{}, false, 640, 360},
		{"hdr_pq_1080p.mp4", rung("360p", 640, 360), media.Filters{TonemapHDR: true}, true, 640, 360},
		{"interlaced_1080i.mp4", rung("360p", 640, 360), media.Filters{Deinterlace: true}, true, 640, 360},
		// Display size after rotation is 720x1280, so the 360p rung is 202x360.
		{"rotated_90.mp4", rung("360p", 202, 360), media.Filters{Rotation: 90}, true, 202, 360},
		{"vfr_phone.mp4", rung("360p", 640, 360), media.Filters{}, true, 640, 360},
		{"silence_60s.mp4", rung("360p", 640, 360), media.Filters{}, true, 640, 360},
	}
	for _, tc := range cases {
		t.Run(tc.fixture, func(t *testing.T) {
			store := newMemStore()
			r := newRunner(t, store)
			r.VideoToolbox = videoToolbox
			url := srv.URL + "/" + tc.fixture
			f := runFetch(t, r, url)
			rendition, metrics := runEncode(t, r, encodeItem(url, f.SHA256, tc.rung, tc.filters, tc.hasAudio))
			if rendition.Width != tc.width || rendition.Height != tc.height || rendition.FrameRate != 30 {
				t.Errorf("got %dx%d @ %v", rendition.Width, rendition.Height, rendition.FrameRate)
			}
			if strings.Contains(rendition.Codecs, "mp4a") != tc.hasAudio {
				t.Errorf("CODECS %q, has audio %v", rendition.Codecs, tc.hasAudio)
			}
			if tc.fixture == "silence_60s.mp4" && metrics["loudnorm"] != false {
				t.Errorf("silent audio should skip loudnorm")
			}
			if tc.fixture == "silence_60s.mp4" && rendition.SegmentCount != 10 {
				t.Errorf("60 s at 6 s segments should be 10 segments, got %d", rendition.SegmentCount)
			}
		})
	}
}

// Rungs of one ladder may come from different encoders (a Mac and a Linux
// worker share the queue), so a player must be able to switch between them at
// any segment: same cut points, same start time, every segment on a keyframe.
func TestVideoToolboxAndX264RungsAlign(t *testing.T) {
	requireVideoToolbox(t)
	srv := fixtureServer(t)
	url := srv.URL + "/silence_60s.mp4"
	timeline := func(videoToolbox bool, r media.Rung, encoder string) string {
		store := newMemStore()
		runner := newRunner(t, store)
		runner.VideoToolbox = videoToolbox
		f := runFetch(t, runner, url)
		_, metrics := runEncode(t, runner, encodeItem(url, f.SHA256, r, media.Filters{}, true))
		if metrics["encoder"] != encoder {
			t.Fatalf("encoded with %v, want %s", metrics["encoder"], encoder)
		}
		dir := t.TempDir()
		for key, data := range store.objects {
			_ = os.WriteFile(filepath.Join(dir, filepath.Base(key)), data, 0o600)
		}
		out, err := exec.Command("ffprobe", "-v", "error", "-select_streams", "v", "-skip_frame", "nokey",
			"-show_entries", "frame=pts_time", "-of", "csv=p=0", filepath.Join(dir, "index.m3u8")).Output()
		if err != nil {
			t.Fatal(err)
		}
		var keyframes []string
		for _, field := range strings.FieldsFunc(string(out), func(r rune) bool { return r == '\n' || r == ',' }) {
			keyframes = append(keyframes, strings.TrimSpace(field))
		}
		playlist, err := media.ParsePlaylist(string(store.objects[prefix+r.Name+"/index.m3u8"]))
		if err != nil {
			t.Fatal(err)
		}
		if len(keyframes) != len(playlist.Segments) {
			t.Errorf("%s: %d keyframes for %d segments", encoder, len(keyframes), len(playlist.Segments))
		}
		return fmt.Sprint(keyframes, playlist.Segments)
	}
	hardware := timeline(true, rung("360p", 640, 360), "h264_videotoolbox")
	software := timeline(false, rung("240p", 426, 240), "libx264")
	if hardware != software {
		t.Errorf("rungs do not align:\n%s\n%s", hardware, software)
	}
}

// Output is tagged BT.709. HD sources without a colour tag are BT.709 already and
// must keep their exact values; ffmpeg would otherwise convert them from BT.601.
func TestUntaggedHDKeepsItsColours(t *testing.T) {
	requireFFmpeg(t)
	dir := t.TempDir()
	source := filepath.Join(dir, "red.mp4")
	if out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:size=1280x720:rate=30:duration=1,format=yuv420p",
		"-c:v", "libx264", "-qp", "10", source).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	luma := func(args ...string) int {
		out, err := exec.Command("ffmpeg", append(append([]string{"-v", "error"}, args...),
			"-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-")...).Output()
		if err != nil || len(out) == 0 {
			t.Fatal(err)
		}
		return int(out[0])
	}
	srv := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer srv.Close()
	store := newMemStore()
	r := newRunner(t, store)
	f := runFetch(t, r, srv.URL+"/red.mp4")
	runEncode(t, r, encodeItem(srv.URL+"/red.mp4", f.SHA256, rung("720p", 1280, 720), media.Filters{}, false))
	for key, data := range store.objects {
		_ = os.WriteFile(filepath.Join(dir, filepath.Base(key)), data, 0o600)
	}
	want, got := luma("-i", source), luma("-i", filepath.Join(dir, "index.m3u8"))
	if got < want-2 || got > want+2 {
		t.Errorf("red has luma %d after encoding, %d in the source", got, want)
	}
}

func TestAudioOnlyRung(t *testing.T) {
	requireFFmpeg(t)
	srv := fixtureServer(t)
	store := newMemStore()
	r := newRunner(t, store)
	url := srv.URL + "/audio_only.m4a"
	f := runFetch(t, r, url)
	rendition, metrics := runEncode(t, r, encodeItem(url, f.SHA256, media.Rung{Name: "audio", AudioK: 128}, media.Filters{}, true))
	if rendition.Codecs != "mp4a.40.2" || rendition.Codec != "aac" || rendition.Width != 0 || rendition.SegmentCount != 2 || metrics["encoder"] != "aac" {
		t.Errorf("unexpected audio rendition: %+v %v", rendition, metrics)
	}
}

// A source that already fits a rung is copied, and encoded rungs follow its
// keyframes. 29.97 fps is the hard case: its keyframes drift off the 6 s grid.
func TestCopiedAndEncodedRungsAlign(t *testing.T) {
	requireFFmpeg(t)
	dir := t.TempDir()
	if out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30000/1001:duration=40",
		"-f", "lavfi", "-i", "sine=duration=40:sample_rate=48000", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
		"-profile:v", "high", "-bf", "2", "-g", "60", "-c:a", "aac", filepath.Join(dir, "src.mp4")).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	srv := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer srv.Close()
	url := srv.URL + "/src.mp4"

	r := newRunner(t, newMemStore())
	result, err := r.Run(context.Background(), workItem(t, 1, "fetch", map[string]any{
		"run_id": "run_test", "source_url": url, "find_segment_cuts": true,
	}), func(float64) {})
	if err != nil {
		t.Fatal(err)
	}
	fetched := result.(map[string]any)
	cuts := fetched["segment_cuts"].([]float64)
	if len(cuts) != 6 {
		t.Fatalf("expected 6 cuts in 40 s, got %v", cuts)
	}

	starts := func(rung media.Rung, encoder string) []float64 {
		store := newMemStore()
		r.Store = store
		payload := encodeItem(url, fetched["sha256"].(string), rung, media.Filters{}, true)
		payload["segment_cuts"] = cuts
		if _, metrics := runEncode(t, r, payload); metrics["encoder"] != encoder {
			t.Errorf("encoder %v, want %s", metrics["encoder"], encoder)
		}
		out := t.TempDir()
		for key, data := range store.objects {
			_ = os.WriteFile(filepath.Join(out, filepath.Base(key)), data, 0o600)
		}
		playlist, _ := media.ParsePlaylist(string(store.objects[prefix+rung.Name+"/index.m3u8"]))
		at := []float64{0}
		for _, s := range playlist.Segments {
			at = append(at, at[len(at)-1]+s.Duration)
		}
		probe, err := r.Tools.Probe(context.Background(), filepath.Join(out, "index.m3u8"))
		if err != nil {
			t.Fatal(err)
		}
		return append(at, media.Summarize(probe).Start)
	}
	copied := rung("720p", 1280, 720)
	copied.Remux = true
	a, b := starts(copied, "copy"), starts(rung("360p", 640, 360), "libx264")
	if len(a) != len(b) {
		t.Fatalf("segment counts differ: %v and %v", a, b)
	}
	for i := range a {
		if d := a[i] - b[i]; d > 0.05 || d < -0.05 { // more than about one frame
			t.Errorf("boundary %d: %.3f copied, %.3f encoded", i, a[i], b[i])
		}
	}
}

func TestAssets(t *testing.T) {
	requireFFmpeg(t)
	fixtures := fixtureServer(t)
	dir := t.TempDir()
	if out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:size=1280x720:rate=30:duration=3,format=gbrp",
		"-vf", "scale=out_color_matrix=bt709,format=yuv420p", filepath.Join(dir, "red.mp4")).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	red := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer red.Close()
	for _, tc := range []struct {
		url            string
		width, height  int
		filters        media.Filters
		poster, sprite string
		tiles          int
	}{
		{fixtures.URL + "/h264_1080p.mp4", 1920, 1080, media.Filters{}, "1280,720", "640,90", 4},
		{fixtures.URL + "/rotated_90.mp4", 720, 1280, media.Filters{Rotation: 90}, "406,720", "150,90", 3},
		{fixtures.URL + "/hdr_pq_1080p.mp4", 1920, 1080, media.Filters{TonemapHDR: true}, "1280,720", "320,90", 2},
		{fixtures.URL + "/interlaced_1080i.mp4", 1920, 1080, media.Filters{Deinterlace: true}, "1280,720", "320,90", 2},
		{fixtures.URL + "/silence_60s.mp4", 640, 360, media.Filters{}, "640,360", "1600,270", 30},
		{red.URL + "/red.mp4", 1280, 720, media.Filters{}, "1280,720", "320,90", 2},
	} {
		t.Run(filepath.Base(tc.url), func(t *testing.T) {
			store := newMemStore()
			r := newRunner(t, store)
			f := runFetch(t, r, tc.url)
			result, err := r.Run(context.Background(), workItem(t, 5, "assets", map[string]any{
				"run_id": "run_test", "source_url": tc.url, "width": tc.width, "height": tc.height, "filters": tc.filters,
				"output_prefix": "p/", "source": map[string]any{"sha256": f.SHA256},
			}), func(float64) {})
			if err != nil {
				t.Fatal(err)
			}
			if assets := result.(map[string]any)["assets"].([]Asset); len(assets) != 3 || assets[1].Metadata["tiles"] != tc.tiles {
				t.Errorf("unexpected assets: %+v", assets)
			}
			out := t.TempDir()
			for key, want := range map[string]string{"p/poster.jpg": tc.poster, "p/thumbs/sprite.jpg": tc.sprite} {
				file := filepath.Join(out, filepath.Base(key))
				_ = os.WriteFile(file, store.objects[key], 0o600)
				size, _ := exec.Command("ffprobe", "-v", "error", "-show_entries", "stream=width,height", "-of", "csv=p=0", file).Output()
				if strings.TrimSpace(string(size)) != want {
					t.Errorf("%s is %s, want %s", key, size, want)
				}
			}
			if cues := strings.Count(string(store.objects["p/thumbs/sprite.vtt"]), "-->"); cues != tc.tiles {
				t.Errorf("%d cues for %d tiles", cues, tc.tiles)
			}
			if strings.HasSuffix(tc.url, "red.mp4") {
				rgb, _ := exec.Command("ffmpeg", "-v", "error", "-i", filepath.Join(out, "poster.jpg"), "-f", "rawvideo", "-pix_fmt", "rgb24", "-").Output()
				if len(rgb) < 3 || rgb[0] < 245 || rgb[1] > 10 || rgb[2] > 10 {
					t.Errorf("a red frame became %v", rgb[:3])
				}
			}
		})
	}
}

func TestRetriesFallBackToSoftware(t *testing.T) {
	r := &Runner{VideoToolbox: true}
	for attempt, want := range map[int]media.Encoder{1: media.VideoToolbox, 2: media.X264} {
		if got := r.encoder(&protocol.WorkItem{Attempt: attempt}, rung("360p", 640, 360)); got != want {
			t.Errorf("attempt %d uses %s, want %s", attempt, got, want)
		}
	}
}

func TestUploadFailureStopsTheEncode(t *testing.T) {
	requireFFmpeg(t)
	srv := fixtureServer(t)
	store := newMemStore()
	store.failOn = "seg_00001.m4s"
	r := newRunner(t, store)
	url := srv.URL + "/silence_60s.mp4"
	f := runFetch(t, r, url)
	_, err := r.Run(context.Background(), workItem(t, 4, "encode",
		encodeItem(url, f.SHA256, rung("360p", 640, 360), media.Filters{}, true)), func(float64) {})
	var fail *failure.Error
	if !errors.As(err, &fail) || fail.Code != failure.UploadFailed || !fail.Retryable {
		t.Fatalf("expected a retryable upload_failed, got %v", err)
	}
	if _, ok := store.objects[prefix+"360p/index.m3u8"]; ok {
		t.Fatal("no playlist may be uploaded after a failed segment")
	}
}

func TestInvalidMediaIsPermanent(t *testing.T) {
	requireFFmpeg(t)
	srv := fixtureServer(t)
	_, err := newRunner(t, newMemStore()).Run(context.Background(), workItem(t, 1, "fetch", map[string]any{
		"run_id": "run_test", "source_url": srv.URL + "/corrupt.mp4",
	}), func(float64) {})
	var fail *failure.Error
	if !errors.As(err, &fail) || fail.Code != failure.InvalidMedia || fail.Retryable {
		t.Fatalf("expected permanent invalid_media, got %v", err)
	}
}

func TestUnknownStage(t *testing.T) {
	_, err := newRunner(t, newMemStore()).Run(context.Background(), &protocol.WorkItem{Stage: "transcribe"}, func(float64) {})
	if !strings.Contains(fmt.Sprint(err), failure.UnsupportedStage) {
		t.Fatalf("got %v", err)
	}
}

func TestAudioStages(t *testing.T) {
	requireFFmpeg(t)
	srv, store := fixtureServer(t), newMemStore()
	r := newRunner(t, store)
	payload := map[string]any{
		"run_id": "run_audio", "source_url": srv.URL + "/speech.m4a", "output_prefix": "p/", "language": "auto", "prompt": "Columbia",
	}
	if _, err := r.Run(context.Background(), workItem(t, 1, "audio", payload), func(float64) {}); err != nil {
		t.Fatal(err)
	}
	m4a := filepath.Join(t.TempDir(), "audio.m4a")
	if err := os.WriteFile(m4a, store.objects["p/audio/audio.m4a"], 0o600); err != nil {
		t.Fatal(err)
	}
	probe, err := r.Tools.Probe(context.Background(), m4a)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{`"codec_name": "aac"`, `"profile": "LC"`, `"sample_rate": "48000"`, `"channels": 2`} {
		if !strings.Contains(string(probe), want) {
			t.Errorf("audio.m4a lacks %s: %s", want, probe)
		}
	}

	// A worker without Whisper refuses the item.
	if _, err := r.Run(context.Background(), workItem(t, 2, "transcribe", payload), func(float64) {}); err == nil {
		t.Error("transcribed without Whisper")
	}
	// The transcriber gets plain 16 kHz mono audio; words stay out unless asked for.
	detector := filepath.Join(t.TempDir(), "detector")
	script := "#!/bin/sh\necho 'Detected 1 speech segments:'\necho 'Speech segment 0: start = 100.00, end = 1500.00'\n"
	if err := os.WriteFile(detector, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	r.Transcription = &transcribe.Engine{Detector: transcribe.Detector{Path: detector}, Transcriber: fakeTranscriber{t}}
	for _, words := range []bool{false, true} {
		payload["word_timestamps"] = words
		if _, err := r.Run(context.Background(), workItem(t, 3, "transcribe", payload), func(float64) {}); err != nil {
			t.Fatal(err)
		}
		transcript := string(store.objects["p/transcript/transcript.json"])
		if !strings.Contains(transcript, `"schema_version":1,"language":"en"`) || strings.Contains(transcript, `"words"`) != words {
			t.Errorf("word_timestamps %v: %s", words, transcript)
		}
	}
	if vtt := string(store.objects["p/transcript/transcript.vtt"]); vtt != "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nColumbia\n" {
		t.Errorf("vtt: %q", vtt)
	}
}

type fakeTranscriber struct{ t *testing.T }

func (f fakeTranscriber) Transcribe(_ context.Context, chunks []transcribe.Chunk, opts transcribe.Options, _ func(float64)) (transcribe.Output, error) {
	info, err := os.Stat(chunks[0].Path)
	if err != nil || len(chunks) != 1 || opts.Prompt != "Columbia" {
		f.t.Errorf("chunks %v, options %+v: %v", chunks, opts, err)
	}
	if want := int64(14.6*transcribe.SampleRate)*2 + 44; info.Size() < want-4 || info.Size() > want+4 {
		f.t.Errorf("chunk is %d bytes, want about %d", info.Size(), want)
	}
	return transcribe.Output{Language: "en", Segments: []transcribe.Segment{
		{Start: 1, End: 2, Text: "Columbia", Words: []transcribe.Word{{W: "Columbia", Start: 1, End: 2}}},
	}}, nil
}

func TestFrame(t *testing.T) {
	requireFFmpeg(t)
	store := newMemStore()
	r := newRunner(t, store)
	dir := t.TempDir()
	// Black for 6 s, then white for 4.
	spec := media.EncodeSpec{
		Source: filepath.Join(dir, "in.mp4"), OutDir: dir, FrameRate: 30, SegmentSeconds: 6, Encoder: media.X264,
		Rung: media.Rung{Name: "360p", Width: 640, Height: 360, CRF: 30, MaxrateK: 900, BufsizeK: 1800},
	}
	if out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=black:s=640x360:r=30:d=6",
		"-f", "lavfi", "-i", "color=white:s=640x360:r=30:d=4", "-filter_complex", "concat", "-pix_fmt", "yuv420p", spec.Source).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	if err := r.Tools.Encode(context.Background(), spec, func(media.Progress) {}); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"index.m3u8", "init.mp4", "seg_00001.m4s", "seg_00002.m4s"} {
		if err := store.PutFile(context.Background(), "p/hls/360p/"+name, filepath.Join(dir, name)); err != nil {
			t.Fatal(err)
		}
	}
	// 5.9 and 6.0 are on either side of the cut. 99 is past the end.
	for at, white := range map[float64]bool{0: false, 5.9: false, 6: true, 9: true, 99: true} {
		item := workItem(t, 1, "frame", map[string]any{
			"time": at, "height": 180, "output_prefix": "p/", "playlist_path": "hls/360p/index.m3u8", "path": "frames/f.jpg",
		})
		if _, err := r.Run(context.Background(), item, func(float64) {}); err != nil {
			t.Fatalf("at %g: %v", at, err)
		}
		picture, err := jpeg.Decode(bytes.NewReader(store.objects["p/frames/f.jpg"]))
		if err != nil {
			t.Fatal(err)
		}
		red, _, _, _ := picture.At(100, 100).RGBA()
		if size := picture.Bounds().Size(); size.X != 320 || size.Y != 180 || (red > 0x8000) != white {
			t.Errorf("at %g: %v, red %x, want white %v", at, size, red, white)
		}
	}
}
