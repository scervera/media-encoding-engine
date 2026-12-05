package media

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// Segment is one media segment listed in a rung playlist.
type Segment struct {
	URI      string
	Duration float64
}

// Playlist is a parsed rung (media) playlist.
type Playlist struct {
	Segments []Segment
	InitURI  string
	EndList  bool
}

// ParsePlaylist reads a VOD media playlist.
func ParsePlaylist(text string) (Playlist, error) {
	var p Playlist
	var pending float64
	havePending := false
	scanner := bufio.NewScanner(strings.NewReader(text))
	first := true
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		if first {
			if line != "#EXTM3U" {
				return p, errors.New("playlist does not start with #EXTM3U")
			}
			first = false
			continue
		}
		switch {
		case strings.HasPrefix(line, "#EXTINF:"):
			value, _, _ := strings.Cut(strings.TrimPrefix(line, "#EXTINF:"), ",")
			d, err := strconv.ParseFloat(value, 64)
			if err != nil {
				return p, fmt.Errorf("bad #EXTINF %q", line)
			}
			pending, havePending = d, true
		case strings.HasPrefix(line, "#EXT-X-MAP:"):
			if _, uri, ok := strings.Cut(line, `URI="`); ok {
				p.InitURI, _, _ = strings.Cut(uri, `"`)
			}
		case line == "#EXT-X-ENDLIST":
			p.EndList = true
		case strings.HasPrefix(line, "#"):
		default:
			if !havePending {
				return p, fmt.Errorf("segment %q has no #EXTINF", line)
			}
			p.Segments = append(p.Segments, Segment{URI: line, Duration: pending})
			havePending = false
		}
	}
	if first {
		return p, errors.New("empty playlist")
	}
	return p, scanner.Err()
}

// Bandwidth computes the master playlist's BANDWIDTH (peak) and AVERAGE-BANDWIDTH
// from segment sizes and durations, in bits per second. The peak is RFC 8216's: the
// highest rate over any run of segments lasting 0.5 to 1.5 target durations. A very
// short last segment therefore cannot inflate it on its own.
func Bandwidth(segments []Segment, sizes map[string]int64) (peak, average int64, err error) {
	var totalBits, totalSeconds, target float64
	for _, s := range segments {
		size, ok := sizes[s.URI]
		if !ok {
			return 0, 0, fmt.Errorf("no size recorded for %s", s.URI)
		}
		if s.Duration <= 0 {
			continue
		}
		totalBits += float64(size * 8)
		totalSeconds += s.Duration
		target = max(target, s.Duration)
	}
	if totalSeconds == 0 {
		return 0, 0, errors.New("playlist has no timed segments")
	}
	for i := range segments {
		var bits, seconds float64
		for _, s := range segments[i:] {
			seconds += s.Duration
			if seconds > 1.5*target {
				break
			}
			bits += float64(sizes[s.URI] * 8)
			if seconds >= 0.5*target {
				peak = max(peak, int64(bits/seconds+0.5))
			}
		}
	}
	return peak, int64(totalBits/totalSeconds + 0.5), nil
}

// AVCCodec reads the RFC 6381 codec string (avc1.PPCCLL) from the avcC box of an
// fMP4 init segment.
func AVCCodec(init []byte) (string, error) {
	index := indexOf(init, []byte("avcC"))
	if index < 4 || index+8 > len(init) {
		return "", errors.New("init segment has no avcC box")
	}
	size := binary.BigEndian.Uint32(init[index-4 : index])
	if size < 12 {
		return "", errors.New("avcC box is too short")
	}
	body := init[index+4:]
	// configurationVersion, AVCProfileIndication, profile_compatibility, AVCLevelIndication
	if body[0] != 1 {
		return "", fmt.Errorf("unexpected avcC version %d", body[0])
	}
	return fmt.Sprintf("avc1.%02x%02x%02x", body[1], body[2], body[3]), nil
}

// HasAudioTrack reports whether an fMP4 init segment declares an AAC track.
func HasAudioTrack(init []byte) bool {
	return indexOf(init, []byte("mp4a")) >= 0
}

// Codecs builds the CODECS attribute for a rung.
func Codecs(init []byte) (string, error) {
	if indexOf(init, []byte("avcC")) < 0 && HasAudioTrack(init) {
		return "mp4a.40.2", nil
	}
	video, err := AVCCodec(init)
	if err != nil {
		return "", err
	}
	if HasAudioTrack(init) {
		return video + ",mp4a.40.2", nil // AAC-LC
	}
	return video, nil
}

func indexOf(data, needle []byte) int { return bytes.Index(data, needle) }

// At returns the segment that holds a moment, and how far into it that is. The last
// segment holds every later moment too, but stops short of its end, where there may be
// no frame.
func (p Playlist) At(seconds float64) (Segment, float64) {
	start := 0.0
	for _, s := range p.Segments[:len(p.Segments)-1] {
		if seconds < start+s.Duration {
			return s, seconds - start
		}
		start += s.Duration
	}
	last := p.Segments[len(p.Segments)-1]
	return last, max(0, min(seconds-start, last.Duration-0.1))
}
