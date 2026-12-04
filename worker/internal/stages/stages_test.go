package stages

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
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
	return media.Rung{Name: name, Width: width, Height: height, CRF: 24, MaxrateK: 800, BufsizeK: 1600, AudioK: 64}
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

func TestNormalizations(t *testing.T) {
	requireFFmpeg(t)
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
