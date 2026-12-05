package transcribe

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// WhisperCpp runs whisper.cpp's whisper-cli: on the GPU through Metal on a Mac, on
// the CPU elsewhere. Flags are checked against v1.9.6.
type WhisperCpp struct {
	Path    string
	Model   string
	Threads int
}

var (
	detectedLanguage = regexp.MustCompile(`auto-detected language: ([a-z]+)`)
	versionLine      = regexp.MustCompile(`whisper\.cpp version: (\S+)`)
)

// stylePrompts show Whisper punctuated text. It copies the style of what came before,
// so a recording that happens to start without punctuation can stay that way to the end.
var stylePrompts = map[string]string{
	"en": "Good morning, everyone. Let's begin.",
	"es": "Buenos días a todos. Comencemos.",
	"fr": "Bonjour à tous. Commençons.",
	"pt": "Bom dia a todos. Vamos começar.",
}

// loopLength is how many identical segments in a row count as a loop.
const loopLength = 4

// Transcribe runs every chunk in one process, so the model loads once.
func (w WhisperCpp) Transcribe(ctx context.Context, chunks []Chunk, opts Options, progress func(float64)) (Output, error) {
	out := Output{Language: opts.Language, Model: w.modelName(), EngineVersion: "whisper.cpp@" + w.version(ctx)}
	if opts.Language == "" || opts.Language == "auto" {
		language, err := w.detectLanguage(ctx, chunks)
		if err != nil {
			return out, err
		}
		out.Language = language
	}
	opts.Language = out.Language

	stop := watchOutputs(chunks, progress)
	err := w.run(ctx, chunks, opts)
	stop()
	if err != nil {
		return out, err
	}
	for _, chunk := range chunks {
		segments, err := readOutput(chunk)
		if err != nil {
			return out, err
		}
		if longestRepeat(segments) >= loopLength {
			// Whisper loops by feeding on its own text. Without that context it may not.
			if err := w.run(ctx, []Chunk{chunk}, opts, "-mc", "0"); err != nil {
				return out, err
			}
			again, err := readOutput(chunk)
			if err != nil {
				return out, err
			}
			if longestRepeat(again) < longestRepeat(segments) {
				segments = again
			}
		}
		out.Repeated = max(out.Repeated, longestRepeat(segments))
		out.Segments = append(out.Segments, segments...)
	}
	return out, nil
}

func (w WhisperCpp) run(ctx context.Context, chunks []Chunk, opts Options, extra ...string) error {
	args := []string{"-m", w.Model, "-l", opts.Language, "-t", strconv.Itoa(max(w.Threads, 1)), "-ojf", "-np"}
	if prompt := strings.TrimSpace(stylePrompts[opts.Language] + " " + opts.Prompt); prompt != "" {
		// Without carrying it, the prompt reaches only the first 30 seconds.
		args = append(args, "--carry-initial-prompt", "--prompt", prompt)
	}
	args = append(args, extra...)
	for _, c := range chunks {
		_ = os.Remove(outputFile(c))
		args = append(args, "-f", c.Path, "-of", strings.TrimSuffix(outputFile(c), ".json"))
	}
	cmd := exec.CommandContext(ctx, w.Path, args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err != nil {
		return failure.Transient(failure.TranscribeFailed, err, "whisper-cli failed: %s", tail(stderr.String()))
	}
	// whisper-cli exits 0 for arguments and languages it does not know.
	for _, c := range chunks {
		if _, err := os.Stat(outputFile(c)); err != nil {
			return failure.Permanent(failure.TranscribeFailed, "whisper-cli wrote no output: %s", tail(stderr.String()))
		}
	}
	return nil
}

// detectLanguage asks once, on the longest chunk. Asking per chunk would let a short
// one come out in another language.
func (w WhisperCpp) detectLanguage(ctx context.Context, chunks []Chunk) (string, error) {
	longest := chunks[0]
	for _, c := range chunks {
		if c.End-c.Start > longest.End-longest.Start {
			longest = c
		}
	}
	out, err := exec.CommandContext(ctx, w.Path, "-m", w.Model, "-l", "auto", "-dl",
		"-t", strconv.Itoa(max(w.Threads, 1)), "-f", longest.Path).CombinedOutput()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if m := detectedLanguage.FindSubmatch(out); err == nil && m != nil {
		return string(m[1]), nil
	}
	return "", failure.Transient(failure.TranscribeFailed, err, "language detection failed: %s", tail(string(out)))
}

func (w WhisperCpp) version(ctx context.Context) string {
	out, _ := exec.CommandContext(ctx, w.Path, "--version").CombinedOutput()
	if m := versionLine.FindSubmatch(out); m != nil {
		return string(m[1])
	}
	return "unknown"
}

func (w WhisperCpp) modelName() string {
	return strings.TrimSuffix(strings.TrimPrefix(filepath.Base(w.Model), "ggml-"), ".bin")
}

func outputFile(c Chunk) string { return strings.TrimSuffix(c.Path, ".wav") + ".json" }

// watchOutputs reports progress as whisper-cli finishes each chunk.
func watchOutputs(chunks []Chunk, progress func(float64)) (stop func()) {
	var total float64
	for _, c := range chunks {
		total += c.End - c.Start
	}
	done := make(chan struct{})
	go func() {
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				var finished float64
				for _, c := range chunks {
					if _, err := os.Stat(outputFile(c)); err == nil {
						finished += c.End - c.Start
					}
				}
				progress(100 * finished / total)
			}
		}
	}()
	return func() { close(done) }
}

func readOutput(c Chunk) ([]Segment, error) {
	data, err := os.ReadFile(outputFile(c))
	if err != nil {
		return nil, failure.Transient(failure.TranscribeFailed, err, "read whisper-cli output")
	}
	type offsets struct{ From, To float64 } // milliseconds
	var parsed struct {
		Transcription []struct {
			Offsets offsets
			Text    string
			Tokens  []struct {
				Text    string
				Offsets offsets
			}
		}
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return nil, failure.Transient(failure.TranscribeFailed, err, "parse whisper-cli output")
	}
	var segments []Segment
	for _, s := range parsed.Transcription {
		text := strings.TrimSpace(s.Text)
		if text == "" {
			continue
		}
		at := func(milliseconds float64) float64 { return min(c.Start+milliseconds/1000, c.End) }
		start, end := at(s.Offsets.From), at(s.Offsets.To)
		var tokens []token
		for _, t := range s.Tokens {
			if !strings.HasPrefix(t.Text, "[_") { // markers such as [_BEG_]
				tokens = append(tokens, token{t.Text, at(t.Offsets.From), at(t.Offsets.To)})
			}
		}
		segments = append(segments, Segment{
			Start: ms(start), End: ms(end), Text: text, Words: wordsFromTokens(s.Text, tokens, start, end),
		})
	}
	return segments, nil
}

// Check reports why this host cannot run whisper.cpp, or nil.
func (w WhisperCpp) Check() error { return check(w.Path, w.Model) }

func check(program, model string) error {
	if _, err := exec.LookPath(program); err != nil {
		return err
	}
	if _, err := os.Stat(model); err != nil {
		return fmt.Errorf("model: %w", err)
	}
	return nil
}
