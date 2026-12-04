package storage

import "testing"

// Must match MediaEngine::Storage.headers_for in the API.
func TestHeadersFor(t *testing.T) {
	cases := map[string]Headers{
		"p/hls/master.m3u8":         {"application/vnd.apple.mpegurl", "public, max-age=30"},
		"p/hls/360p/index.m3u8":     {"application/vnd.apple.mpegurl", "public, max-age=300"},
		"p/hls/360p/seg_00001.m4s":  {"video/mp4", Immutable},
		"p/hls/360p/init.mp4":       {"video/mp4", Immutable},
		"p/hls/360p/rendition.json": {"application/json", Immutable},
		"p/poster.jpg":              {"image/jpeg", Immutable},
		"p/thumbs/sprite.vtt":       {"text/vtt", Immutable},
		"p/audio/audio.m4a":         {"audio/mp4", Immutable},
	}
	for key, want := range cases {
		if got := HeadersFor(key, false); got != want {
			t.Errorf("%s: got %+v, want %+v", key, got, want)
		}
	}
	if got := HeadersFor("p/hls/master.m3u8", true); got.CacheControl != "public, max-age=300" {
		t.Errorf("ready master: %+v", got)
	}
}
