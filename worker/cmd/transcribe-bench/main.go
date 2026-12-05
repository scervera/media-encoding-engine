// Command transcribe-bench transcribes one file the way the worker does and prints
// how long it took (scripts/benchmark-transcribe.sh).
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/transcribe"
)

func main() {
	log.SetFlags(0)
	tools := media.Tools{FFmpeg: "ffmpeg", FFprobe: "ffprobe"}
	w := transcribe.WhisperCpp{Threads: 8}
	d := transcribe.Detector{}
	flag.StringVar(&w.Path, "whisper", "whisper-cli", "whisper-cli")
	flag.StringVar(&w.Model, "model", "", "Whisper model")
	flag.StringVar(&d.Path, "vad", "whisper-vad-speech-segments", "speech detector")
	flag.StringVar(&d.Model, "vad-model", "", "speech detection model")
	out := flag.String("vtt", "", "write the captions here")
	flag.Parse()
	source, ctx := flag.Arg(0), context.Background()

	dir, err := os.MkdirTemp("", "transcribe-bench")
	check(err)
	defer os.RemoveAll(dir)
	probe, err := tools.Probe(ctx, source)
	check(err)
	duration := media.Summarize(probe).Duration
	started := time.Now()
	wav := filepath.Join(dir, "audio.wav")
	check(tools.SpeechWAV(ctx, source, wav))
	extracted := time.Since(started)
	t, repeated, err := (transcribe.Engine{Detector: d, Transcriber: w}).Run(ctx, wav, dir, duration,
		transcribe.Options{Language: "auto"}, func(float64) {})
	check(err)
	total := time.Since(started)
	if *out != "" {
		check(os.WriteFile(*out, []byte(transcribe.VTT(t.Segments)), 0o600))
	}
	fmt.Printf("%s | %.0f s of audio | extract %.1f s | total %.1f s | %.1fx | %d segments | longest repeat %d\n",
		t.Model, duration, extracted.Seconds(), total.Seconds(), duration/total.Seconds(), len(t.Segments), repeated)
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
