package transcribe

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// Hosted calls an OpenAI-compatible /audio/transcriptions endpoint. It sends the
// audio to a third party, so it runs only when configured.
type Hosted struct {
	// URL is the API's base, for example https://api.openai.com/v1.
	URL    string
	APIKey string
	Model  string
	HTTP   *http.Client
}

// Transcribe sends one request per chunk.
func (h Hosted) Transcribe(ctx context.Context, chunks []Chunk, opts Options, progress func(float64)) (Output, error) {
	out := Output{Language: opts.Language, Model: h.Model, EngineVersion: "hosted"}
	for i, chunk := range chunks {
		answer, err := h.request(ctx, chunk, opts)
		if err != nil {
			return out, err
		}
		if opts.Language == "" || opts.Language == "auto" {
			// One language for the whole recording, as in WhisperCpp.
			opts.Language = languageCode(answer.Language)
			out.Language = opts.Language
		}
		var segments []Segment
		for _, s := range answer.Segments {
			text := strings.TrimSpace(s.Text)
			if text == "" {
				continue
			}
			start, end := min(chunk.Start+s.Start, chunk.End), min(chunk.Start+s.End, chunk.End)
			segment := Segment{Start: ms(start), End: ms(end), Text: text}
			for _, w := range answer.Words {
				if middle := (w.Start + w.End) / 2; middle >= s.Start && middle < s.End {
					segment.Words = append(segment.Words, Word{
						W: w.Word, Start: ms(min(chunk.Start+w.Start, chunk.End)), End: ms(min(chunk.Start+w.End, chunk.End)),
					})
				}
			}
			// The API's words have no punctuation. Use the text's own when they match up.
			if fields := strings.Fields(text); len(fields) == len(segment.Words) {
				for i := range fields {
					segment.Words[i].W = fields[i]
				}
			} else {
				segment.Words = spreadWords(text, start, end)
			}
			segments = append(segments, segment)
		}
		out.Repeated = max(out.Repeated, longestRepeat(segments))
		out.Segments = append(out.Segments, segments...)
		progress(100 * float64(i+1) / float64(len(chunks)))
	}
	return out, nil
}

type hostedAnswer struct {
	Language string `json:"language"`
	Segments []struct {
		Start float64 `json:"start"`
		End   float64 `json:"end"`
		Text  string  `json:"text"`
	} `json:"segments"`
	Words []struct {
		Word  string  `json:"word"`
		Start float64 `json:"start"`
		End   float64 `json:"end"`
	} `json:"words"`
}

func (h Hosted) request(ctx context.Context, chunk Chunk, opts Options) (hostedAnswer, error) {
	var answer hostedAnswer
	audio, err := os.ReadFile(chunk.Path)
	if err != nil {
		return answer, failure.Transient(failure.DiskPressure, err, "read audio")
	}
	var body bytes.Buffer
	form := multipart.NewWriter(&body)
	file, _ := form.CreateFormFile("file", filepath.Base(chunk.Path))
	_, _ = file.Write(audio)
	fields := [][2]string{
		{"model", h.Model}, {"response_format", "verbose_json"},
		{"timestamp_granularities[]", "segment"}, {"timestamp_granularities[]", "word"},
	}
	if opts.Language != "" && opts.Language != "auto" {
		fields = append(fields, [2]string{"language", opts.Language})
	}
	if opts.Prompt != "" {
		fields = append(fields, [2]string{"prompt", opts.Prompt})
	}
	for _, f := range fields {
		_ = form.WriteField(f[0], f[1])
	}
	_ = form.Close()

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(h.URL, "/")+"/audio/transcriptions", &body)
	if err != nil {
		return answer, failure.Permanent(failure.TranscribeFailed, "hosted transcription: %v", err)
	}
	req.Header.Set("Authorization", "Bearer "+h.APIKey)
	req.Header.Set("Content-Type", form.FormDataContentType())
	client := h.HTTP
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(req)
	if err != nil {
		return answer, failure.Transient(failure.TranscribeFailed, err, "hosted transcription")
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 32<<20))
	if err != nil {
		return answer, failure.Transient(failure.TranscribeFailed, err, "hosted transcription")
	}
	if resp.StatusCode != http.StatusOK {
		err := fmt.Errorf("status %d: %s", resp.StatusCode, tail(string(data)))
		if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
			return answer, failure.Transient(failure.TranscribeFailed, err, "hosted transcription")
		}
		return answer, failure.Permanent(failure.TranscribeFailed, "hosted transcription: %v", err)
	}
	if err := json.Unmarshal(data, &answer); err != nil {
		return answer, failure.Transient(failure.TranscribeFailed, err, "parse hosted transcription")
	}
	return answer, nil
}

// Fallback tries Primary, then Secondary if that fails or takes too long.
type Fallback struct {
	Primary, Secondary Transcriber
	// OnFallback is called with the reason.
	OnFallback func(error)
}

// Transcribe gives Primary half of the time left, so Secondary has the rest.
func (f Fallback) Transcribe(ctx context.Context, chunks []Chunk, opts Options, progress func(float64)) (Output, error) {
	primaryCtx := ctx
	if deadline, ok := ctx.Deadline(); ok {
		var cancel context.CancelFunc
		primaryCtx, cancel = context.WithTimeout(ctx, time.Until(deadline)/2)
		defer cancel()
	}
	out, err := f.Primary.Transcribe(primaryCtx, chunks, opts, progress)
	if err == nil || ctx.Err() != nil {
		return out, err
	}
	if errors.Is(err, context.DeadlineExceeded) {
		err = errors.New("local transcription was too slow")
	}
	if f.OnFallback != nil {
		f.OnFallback(err)
	}
	return f.Secondary.Transcribe(ctx, chunks, opts, progress)
}
