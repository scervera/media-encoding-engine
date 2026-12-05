// Package transcribe turns speech into the engine's transcript: it finds the speech,
// cuts the audio at long pauses and hands the pieces to a Transcriber
// (docs/decisions/0008-transcription.md).
package transcribe

import (
	"context"
	"math"
	"strings"
	"unicode/utf8"
)

// Transcript is transcript.json, version 1 (docs/transcript.schema.json).
type Transcript struct {
	SchemaVersion int       `json:"schema_version"`
	Language      string    `json:"language"`
	Duration      float64   `json:"duration"`
	Model         string    `json:"model"`
	EngineVersion string    `json:"engine_version"`
	Segments      []Segment `json:"segments"`
}

// Segment is a stretch of text. Words are always filled in here, because captions
// are cut by them, and left out of transcript.json unless the request asked.
type Segment struct {
	ID    int     `json:"id"`
	Start float64 `json:"start"`
	End   float64 `json:"end"`
	Text  string  `json:"text"`
	Words []Word  `json:"words,omitempty"`
}

// Word is one word with its times in seconds.
type Word struct {
	W     string  `json:"w"`
	Start float64 `json:"start"`
	End   float64 `json:"end"`
}

// WithoutWords returns a copy for requests that did not ask for word timings.
func (t Transcript) WithoutWords() Transcript {
	segments := make([]Segment, len(t.Segments))
	for i, s := range t.Segments {
		s.Words = nil
		segments[i] = s
	}
	t.Segments = segments
	return t
}

// Chunk is a WAV file holding part of the audio.
type Chunk struct {
	Span
	Path string
}

// Options come from the request.
type Options struct {
	// Language is a code such as "en", or "auto".
	Language string
	// Prompt lists names and terms likely to appear.
	Prompt string
}

// Output is what a Transcriber found, with times relative to the whole audio.
type Output struct {
	Language      string
	Model         string
	EngineVersion string
	Segments      []Segment
	// Repeated is the longest run of identical segments, a sign of Whisper looping.
	Repeated int
}

// Transcriber is a speech-to-text engine.
type Transcriber interface {
	Transcribe(ctx context.Context, chunks []Chunk, opts Options, progress func(float64)) (Output, error)
}

// token is a piece of a segment's text with its times.
type token struct {
	text       string
	start, end float64
}

// wordsFromTokens times each word of text by the tokens that spell it. Tokens can
// split a multi-byte letter. JSON decoding turns each such byte into U+FFFD, so one
// of those counts as one byte of the text.
func wordsFromTokens(text string, tokens []token, start, end float64) []Word {
	type piece struct {
		until      int // byte offset in text
		start, end float64
	}
	var pieces []piece
	offset := 0
	for _, t := range tokens {
		for _, r := range t.text {
			if r == utf8.RuneError {
				offset++
			} else {
				offset += utf8.RuneLen(r)
			}
		}
		pieces = append(pieces, piece{offset, t.start, t.end})
	}
	if offset != len(text) {
		return spreadWords(text, start, end)
	}
	at := func(offset int) piece {
		for _, p := range pieces {
			if offset < p.until {
				return p
			}
		}
		return pieces[len(pieces)-1]
	}
	var words []Word
	position, previous := 0, start
	for _, w := range strings.Fields(text) {
		from := position + strings.Index(text[position:], w)
		position = from + len(w)
		// Whisper's times can overlap by a little or run past the segment.
		wordStart := min(max(at(from).start, previous), end)
		wordEnd := min(max(at(position-1).end, wordStart), end)
		words = append(words, Word{W: w, Start: ms(wordStart), End: ms(wordEnd)})
		previous = wordEnd
	}
	return words
}

// spreadWords estimates word times from word lengths.
func spreadWords(text string, start, end float64) []Word {
	fields := strings.Fields(text)
	total := 0
	for _, w := range fields {
		total += utf8.RuneCountInString(w) + 1
	}
	var words []Word
	at := start
	for _, w := range fields {
		next := at + (end-start)*float64(utf8.RuneCountInString(w)+1)/float64(total)
		words = append(words, Word{W: w, Start: ms(at), End: ms(next)})
		at = next
	}
	return words
}

// longestRepeat is the longest run of consecutive segments with the same text.
func longestRepeat(segments []Segment) int {
	longest, run, previous := 0, 0, ""
	for _, s := range segments {
		text := strings.ToLower(strings.TrimSpace(s.Text))
		if text == previous {
			run++
		} else {
			run, previous = 1, text
		}
		longest = max(longest, run)
	}
	return longest
}

func ms(seconds float64) float64 { return math.Round(seconds*1000) / 1000 }
