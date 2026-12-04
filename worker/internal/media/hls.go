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

// Bandwidth computes the master playlist's BANDWIDTH (peak segment bitrate) and
// AVERAGE-BANDWIDTH from segment sizes and durations, in bits per second.
func Bandwidth(segments []Segment, sizes map[string]int64) (peak, average int64, err error) {
	var totalBits, totalSeconds float64
	for _, s := range segments {
		size, ok := sizes[s.URI]
		if !ok {
			return 0, 0, fmt.Errorf("no size recorded for %s", s.URI)
		}
		if s.Duration <= 0 {
			continue
		}
		bits := float64(size * 8)
		if rate := int64(bits/s.Duration + 0.5); rate > peak {
			peak = rate
		}
		totalBits += bits
		totalSeconds += s.Duration
	}
	if totalSeconds == 0 {
		return 0, 0, errors.New("playlist has no timed segments")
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
