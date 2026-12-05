package transcribe

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/santhosh-tekuri/jsonschema/v6"
)

func TestPlanChunks(t *testing.T) {
	if got := PlanChunks(nil, 60); len(got) != 0 {
		t.Errorf("silence: %v", got)
	}
	// A long pause splits, a short one does not. Padding stays inside the audio.
	got := PlanChunks([]Span{{0, 10}, {12, 20}, {80, 90}}, 90.1)
	want := []Span{{0, 20.3}, {79.7, 90.1}}
	if len(got) != 2 || math.Abs(got[0].End-want[0].End) > 1e-9 || got[0].Start != 0 ||
		math.Abs(got[1].Start-want[1].Start) > 1e-9 || math.Abs(got[1].End-want[1].End) > 1e-9 {
		t.Errorf("got %v, want %v", got, want)
	}

	// 45 minutes without a long pause: cut at the longest pauses available.
	var speech []Span
	for at := 0.0; at < 2700; at += 10 {
		end := at + 9.5
		if at == 450 {
			end = at + 7
		}
		speech = append(speech, Span{at, end})
	}
	chunks := PlanChunks(speech, 2700)
	if math.Abs(chunks[0].End-457.3) > 1e-9 {
		t.Errorf("first cut at %v, want the pause after 457", chunks[0])
	}
	checkChunks(t, chunks)
	// One unbroken stretch, such as music taken for speech.
	checkChunks(t, PlanChunks([]Span{{5, 2000}}, 2000))
}

func checkChunks(t *testing.T, chunks []Span) {
	t.Helper()
	for i, c := range chunks {
		if c.End-c.Start > maxChunk+2*chunkPad || c.End <= c.Start {
			t.Errorf("chunk %d is %v", i, c)
		}
		if i > 0 && c.Start < chunks[i-1].End-1e-9 {
			t.Errorf("chunk %d overlaps: %v then %v", i, chunks[i-1], c)
		}
	}
}

func TestWordsFromTokens(t *testing.T) {
	// Whisper can split a letter's bytes across tokens.
	text := " Jesús habló."
	got := wordsFromTokens(text, []token{
		{" Jes", 1, 1.2}, {"�", 1.2, 1.3}, {"�s", 1.3, 1.5}, {" habl", 1.4, 1.8}, {"ó", 1.8, 2}, {".", 2, 9},
	}, 1, 2.5)
	want := []Word{{"Jesús", 1, 1.5}, {"habló.", 1.5, 2.5}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
	// Tokens that do not spell the text: estimate.
	if got := wordsFromTokens(" a b", []token{{" x", 0, 1}}, 0, 4); !reflect.DeepEqual(got, []Word{{"a", 0, 2}, {"b", 2, 4}}) {
		t.Errorf("estimated %v", got)
	}
}

var cueTimes = regexp.MustCompile(`(?m)^(\d\d):(\d\d):(\d\d\.\d{3}) --> (\d\d):(\d\d):(\d\d\.\d{3})$`)

// checkVTT holds captions to the spec's rules.
func checkVTT(t *testing.T, vtt string) int {
	t.Helper()
	blocks := strings.Split(strings.TrimSpace(vtt), "\n\n")
	if blocks[0] != "WEBVTT" {
		t.Fatalf("header: %q", blocks[0])
	}
	seconds := func(h, m, s string) float64 {
		d, err := time.ParseDuration(h + "h" + m + "m" + s + "s")
		if err != nil {
			t.Fatal(err)
		}
		return d.Seconds()
	}
	previous := 0.0
	for _, block := range blocks[1:] {
		lines := strings.Split(block, "\n")
		m := cueTimes.FindStringSubmatch(lines[0])
		if m == nil {
			t.Fatalf("cue times: %q", block)
		}
		start, end := seconds(m[1], m[2], m[3]), seconds(m[4], m[5], m[6])
		if length := end - start; length < minCue-0.002 || length > maxCue+0.002 {
			t.Errorf("cue lasts %.3f s: %q", length, block)
		}
		if start < previous-0.0005 {
			t.Errorf("cue overlaps the one before: %q", block)
		}
		previous = end
		if len(lines) > 3 {
			t.Errorf("too many lines: %q", block)
		}
		for _, line := range lines[1:] {
			if utf8.RuneCountInString(line) > lineLength {
				t.Errorf("line too long: %q", line)
			}
		}
	}
	return len(blocks) - 1
}

func checkSchema(t *testing.T, transcript Transcript) {
	t.Helper()
	schema, err := jsonschema.NewCompiler().Compile("../../../docs/transcript.schema.json")
	if err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(transcript)
	value, _ := jsonschema.UnmarshalJSON(bytes.NewReader(data))
	if err := schema.Validate(value); err != nil {
		t.Errorf("transcript.json: %v", err)
	}
}

func TestSchema(t *testing.T) {
	segments := []Segment{{Start: 0, End: 2, Text: "Good morning.", Words: spreadWords("Good morning.", 0, 2)}}
	transcript := Transcript{SchemaVersion: 1, Language: "en", Duration: 2, Model: "m", EngineVersion: "e", Segments: segments}
	checkSchema(t, transcript)
	checkSchema(t, transcript.WithoutWords())
}

func TestVTT(t *testing.T) {
	if got := VTT(nil); got != "WEBVTT\n" {
		t.Errorf("no speech: %q", got)
	}
	long := "Good morning, everyone. Today we read from the book of Ruth, and we will see how ordinary faithfulness " +
		"changes a family, a town and in the end the whole story of the people of God. Amen."
	segments := []Segment{
		{Start: 0, End: 12, Words: spreadWords(long, 0, 12)},
		{Start: 12, End: 12.2, Words: spreadWords("Yes.", 12, 12.2)},
		{Start: 72, End: 90, Words: spreadWords("Slow words here.", 72, 90)},
		{Start: 3600, End: 3601, Words: spreadWords("Tom & <Jerry>", 3600, 3601)},
		{Start: 3605, End: 3615, Words: spreadWords(strings.Repeat("神", 130), 3605, 3615)},
	}
	vtt := VTT(segments)
	checkVTT(t, vtt)
	for _, want := range []string{"Good morning, everyone. Today we read\n", "01:00:00.000 --> 01:00:01.000\nTom &amp; &lt;Jerry&gt;\n"} {
		if !strings.Contains(vtt, want) {
			t.Errorf("no %q in\n%s", want, vtt)
		}
	}
}

func TestHosted(t *testing.T) {
	var languages []string
	status := http.StatusOK
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/audio/transcriptions" || r.Header.Get("Authorization") != "Bearer key" {
			t.Errorf("request %s %v", r.URL, r.Header)
		}
		file, _, err := r.FormFile("file")
		if err != nil {
			t.Error(err)
			return
		}
		audio, _ := io.ReadAll(file)
		if string(audio) != "audio" || r.FormValue("prompt") != "Ruth" || r.FormValue("response_format") != "verbose_json" {
			t.Errorf("form %v", r.Form)
		}
		languages = append(languages, r.FormValue("language"))
		w.WriteHeader(status)
		_, _ = io.WriteString(w, `{"language":"spanish","segments":[{"start":0,"end":2,"text":" Hola, Rut."}],
			"words":[{"word":"Hola","start":0.1,"end":0.5},{"word":"Rut","start":0.6,"end":1}]}`)
	}))
	defer srv.Close()
	path := filepath.Join(t.TempDir(), "a.wav")
	if err := os.WriteFile(path, []byte("audio"), 0o600); err != nil {
		t.Fatal(err)
	}
	h := Hosted{URL: srv.URL + "/v1", APIKey: "key", Model: "whisper-1"}
	chunks := []Chunk{{Span{10, 20}, path}, {Span{30, 40}, path}}
	out, err := h.Transcribe(context.Background(), chunks, Options{Language: "auto", Prompt: "Ruth"}, func(float64) {})
	if err != nil {
		t.Fatal(err)
	}
	if out.Language != "es" || !reflect.DeepEqual(languages, []string{"", "es"}) {
		t.Errorf("language %q, sent %q", out.Language, languages)
	}
	want := Segment{Start: 30, End: 32, Text: "Hola, Rut.", Words: []Word{{"Hola,", 30.1, 30.5}, {"Rut.", 30.6, 31}}}
	if len(out.Segments) != 2 || !reflect.DeepEqual(out.Segments[1], want) {
		t.Errorf("segments %+v", out.Segments)
	}
	status = http.StatusUnauthorized
	if _, err := h.Transcribe(context.Background(), chunks, Options{Prompt: "Ruth"}, func(float64) {}); err == nil {
		t.Error("a 401 was accepted")
	}
}

type fake func(context.Context) (Output, error)

func (f fake) Transcribe(ctx context.Context, _ []Chunk, _ Options, _ func(float64)) (Output, error) {
	return f(ctx)
}

func TestFallback(t *testing.T) {
	hosted := fake(func(context.Context) (Output, error) { return Output{Model: "hosted"}, nil })
	for name, local := range map[string]fake{
		"fails":    func(context.Context) (Output, error) { return Output{}, errors.New("no GPU") },
		"too slow": func(ctx context.Context) (Output, error) { <-ctx.Done(); return Output{}, ctx.Err() },
	} {
		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		var reason error
		out, err := Fallback{local, hosted, func(err error) { reason = err }}.Transcribe(ctx, nil, Options{}, nil)
		if err != nil || out.Model != "hosted" || reason == nil {
			t.Errorf("%s: %v %v, reason %v", name, out, err, reason)
		}
		cancel()
	}
}

// Runs the real whisper.cpp when WHISPER_CPP_PATH, WHISPER_VAD_PATH, WHISPER_MODEL
// and WHISPER_VAD_MODEL are set.
func TestWhisperCpp(t *testing.T) {
	w := WhisperCpp{Path: os.Getenv("WHISPER_CPP_PATH"), Model: os.Getenv("WHISPER_MODEL"), Threads: 4}
	if w.Path == "" || w.Check() != nil {
		t.Skip("whisper.cpp is not set up")
	}
	engine := Engine{Detector{os.Getenv("WHISPER_VAD_PATH"), os.Getenv("WHISPER_VAD_MODEL")}, w}
	dir := t.TempDir()
	run := func(name string, opts Options, filter string, inputs ...string) Transcript {
		t.Helper()
		wav := filepath.Join(dir, name+".wav")
		args := []string{"-v", "error", "-y"}
		for _, in := range inputs {
			args = append(args, "-i", filepath.Join("../../../fixtures", in))
		}
		args = append(args, "-filter_complex", filter, "-map", "[a]", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
			"-fflags", "+bitexact", "-map_metadata", "-1", wav)
		if out, err := exec.Command("ffmpeg", args...).CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, out)
		}
		info, _ := os.Stat(wav)
		duration := float64(info.Size()-wavHeader) / 2 / SampleRate
		transcript, _, err := engine.Run(context.Background(), wav, dir, duration, opts, func(float64) {})
		if err != nil {
			t.Fatal(err)
		}
		checkVTT(t, VTT(transcript.Segments))
		checkSchema(t, transcript)
		checkSchema(t, transcript.WithoutWords())
		return transcript
	}

	if got := run("silence", Options{Language: "auto"}, "[0:a]anull[a]", "silence_60s.mp4"); len(got.Segments) != 0 || got.Language != "und" {
		t.Errorf("silence: %+v", got)
	}
	// Speech, 60 s of silence, the same speech again.
	gap := run("gap", Options{Language: "auto", Prompt: "Columbia"},
		"[0:a]aresample=16000,aformat=channel_layouts=mono,asplit[x][y];[1:a]aresample=16000,aformat=channel_layouts=mono[s];[x][s][y]concat=n=3:v=0:a=1[a]",
		"speech.m4a", "silence_60s.mp4")
	data, _ := json.Marshal(gap)
	if gap.Language != "en" || len(gap.Segments) < 2 {
		t.Fatalf("speech: %s", data)
	}
	for _, s := range gap.Segments {
		if s.End-s.Start > 35 {
			t.Errorf("a segment spans the silence: %+v", s)
		}
	}
	text := strings.ToLower(string(data))
	if strings.Count(text, `columbia"`) < 2 {
		t.Errorf("text: %s", data)
	}
	if _, err := w.Transcribe(context.Background(), []Chunk{{Span{0, 5}, filepath.Join(dir, "gap.wav")}},
		Options{Language: "zz"}, func(float64) {}); err == nil {
		t.Error("an unknown language was accepted")
	}
}
