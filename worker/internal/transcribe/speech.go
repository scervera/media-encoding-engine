package transcribe

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strconv"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// Span is a stretch of time in seconds.
type Span struct{ Start, End float64 }

// SampleRate of the mono 16-bit audio Whisper takes.
const SampleRate = 16000

const (
	// splitPause is a silence long enough to cut at. Whisper invents text in long
	// silences, so they never reach it.
	splitPause = 5.0
	// maxChunk keeps a loop from spreading, and a WAV below hosted APIs' 25 MB limit.
	maxChunk = 600.0
	chunkPad = 0.3
)

// Detector finds speech with whisper.cpp's voice activity detection.
type Detector struct{ Path, Model string }

// Check reports why this host cannot detect speech, or nil.
func (d Detector) Check() error { return check(d.Path, d.Model) }

var speechLine = regexp.MustCompile(`(?m)^Speech segment \d+: start = ([0-9.]+), end = ([0-9.]+)`)

// Detect returns the stretches of speech in a WAV file.
func (d Detector) Detect(ctx context.Context, wav string) ([]Span, error) {
	// The model is tiny: more threads only slow it down.
	cmd := exec.CommandContext(ctx, d.Path, "-vm", d.Model, "-np", "-t", "1", "-f", wav)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	// The tool also exits 0 for arguments it does not know.
	if err != nil || !bytes.Contains(out, []byte("speech segments")) {
		return nil, failure.Transient(failure.TranscribeFailed, err, "speech detection failed: %s", tail(stderr.String()))
	}
	var spans []Span
	for _, m := range speechLine.FindAllSubmatch(out, -1) {
		start, _ := strconv.ParseFloat(string(m[1]), 64)
		end, _ := strconv.ParseFloat(string(m[2]), 64)
		spans = append(spans, Span{start / 100, end / 100}) // centiseconds
	}
	return spans, nil
}

// PlanChunks groups speech into pieces to transcribe: cut at every long pause, and
// at the longest pause available where a piece would be too long.
func PlanChunks(speech []Span, duration float64) []Span {
	var chunks []Span
	for len(speech) > 0 {
		limit := speech[0].Start + maxChunk
		n := 1 // how many spans go in this chunk
		for n < len(speech) && speech[n].Start-speech[n-1].End < splitPause && speech[n].End <= limit {
			n++
		}
		if speech[0].End > limit { // no pause at all
			chunks = append(chunks, Span{speech[0].Start, limit})
			speech = append([]Span{{limit, speech[0].End}}, speech[1:]...)
			continue
		}
		if n < len(speech) && speech[n].Start-speech[n-1].End < splitPause {
			best := n
			for i := n; i > 0 && speech[i-1].End > speech[0].Start+maxChunk/2; i-- {
				if speech[i].Start-speech[i-1].End > speech[best].Start-speech[best-1].End {
					best = i
				}
			}
			n = best
		}
		chunks = append(chunks, Span{speech[0].Start, speech[n-1].End})
		speech = speech[n:]
	}
	// Keep a little silence around each piece, without overlap.
	padded := make([]Span, len(chunks))
	for i, c := range chunks {
		before, after := c.Start, duration-c.End
		if i > 0 {
			before = (c.Start - chunks[i-1].End) / 2
		}
		if i < len(chunks)-1 {
			after = (chunks[i+1].Start - c.End) / 2
		}
		padded[i] = Span{c.Start - min(chunkPad, max(before, 0)), c.End + min(chunkPad, max(after, 0))}
	}
	return padded
}

const wavHeader = 44

// CutWAV copies part of a 16 kHz mono 16-bit WAV that has a plain 44-byte header.
func CutWAV(src, dest string, span Span) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	from := int64(span.Start*SampleRate) * 2
	size := int64((span.End-span.Start)*SampleRate) * 2
	info, err := in.Stat()
	if err != nil {
		return err
	}
	size = min(size, info.Size()-wavHeader-from)
	if size <= 0 {
		return fmt.Errorf("no audio at %.1f s", span.Start)
	}
	out, err := os.Create(dest)
	if err != nil {
		return err
	}
	defer out.Close()
	var h bytes.Buffer
	h.WriteString("RIFF")
	_ = binary.Write(&h, binary.LittleEndian, uint32(size+wavHeader-8))
	h.WriteString("WAVEfmt ")
	for _, v := range []any{uint32(16), uint16(1), uint16(1), uint32(SampleRate), uint32(SampleRate * 2), uint16(2), uint16(16)} {
		_ = binary.Write(&h, binary.LittleEndian, v)
	}
	h.WriteString("data")
	_ = binary.Write(&h, binary.LittleEndian, uint32(size))
	if _, err := out.Write(h.Bytes()); err != nil {
		return err
	}
	if _, err := io.Copy(out, io.NewSectionReader(in, wavHeader+from, size)); err != nil {
		return err
	}
	return out.Close()
}

func tail(s string) string {
	if len(s) > 400 {
		return "..." + s[len(s)-400:]
	}
	return s
}
