package transcribe

import (
	"fmt"
	"math"
	"strings"
	"unicode/utf8"
)

const (
	lineLength  = 42
	minCue      = 1.0
	maxCue      = 7.0
	sentenceCue = 2.0 // a cue this long may end with its sentence
	cuePause    = 1.5 // a pause this long ends a cue
)

type cue struct {
	start, end float64
	words      []string
}

// VTT writes captions: at most two lines of 42 characters, 1 to 7 seconds each,
// never overlapping.
func VTT(segments []Segment) string {
	var b strings.Builder
	b.WriteString("WEBVTT\n")
	for _, c := range cues(segments) {
		lines, _ := wrap(c.words)
		text := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(strings.Join(lines, "\n"))
		fmt.Fprintf(&b, "\n%s --> %s\n%s\n", timestamp(c.start), timestamp(c.end), text)
	}
	return b.String()
}

func cues(segments []Segment) []cue {
	var out []cue
	for _, s := range segments {
		for _, w := range splitLong(s.Words) {
			if n := len(out); n > 0 {
				last := &out[n-1]
				_, fits := wrap(append(last.words[:len(last.words):len(last.words)], w.W))
				previous := last.words[len(last.words)-1]
				ended := strings.ContainsRune(".?!", rune(previous[len(previous)-1]))
				if fits && w.End-last.start <= maxCue && w.Start-last.end < cuePause &&
					!(ended && last.end-last.start >= sentenceCue) {
					last.words = append(last.words, w.W)
					last.end = max(last.end, w.End)
					continue
				}
			}
			out = append(out, cue{w.Start, w.End, []string{w.W}})
		}
	}
	for i := range out {
		c := &out[i]
		if i > 0 && c.start < out[i-1].end {
			c.start = out[i-1].end
		}
		c.end = min(max(c.end, c.start+minCue), c.start+maxCue)
		if i < len(out)-1 && c.end > out[i+1].start {
			// Short on time: borrow a little from the next cue rather than flash by.
			c.end = max(out[i+1].start, min(c.end, c.start+minCue))
		}
	}
	return out
}

// splitLong breaks up "words" longer than a line, as in languages without spaces.
func splitLong(words []Word) []Word {
	var out []Word
	for _, w := range words {
		runes := []rune(w.W)
		for len(runes) > lineLength {
			share := (w.End - w.Start) * lineLength / float64(len(runes))
			out = append(out, Word{W: string(runes[:lineLength]), Start: w.Start, End: w.Start + share})
			runes, w.Start = runes[lineLength:], w.Start+share
		}
		out = append(out, Word{W: string(runes), Start: w.Start, End: w.End})
	}
	return out
}

// wrap sets words on one line, or on two as even as possible. It reports whether
// they fit.
func wrap(words []string) ([]string, bool) {
	one := strings.Join(words, " ")
	if utf8.RuneCountInString(one) <= lineLength {
		return []string{one}, true
	}
	var best []string
	shortest := math.MaxInt
	for i := 1; i < len(words); i++ {
		first, second := strings.Join(words[:i], " "), strings.Join(words[i:], " ")
		if longer := max(utf8.RuneCountInString(first), utf8.RuneCountInString(second)); longer < shortest {
			shortest, best = longer, []string{first, second}
		}
	}
	if best == nil {
		return []string{one}, false
	}
	return best, shortest <= lineLength
}

func timestamp(seconds float64) string {
	total := int64(math.Round(seconds * 1000))
	return fmt.Sprintf("%02d:%02d:%02d.%03d", total/3600000, total/60000%60, total/1000%60, total%1000)
}
