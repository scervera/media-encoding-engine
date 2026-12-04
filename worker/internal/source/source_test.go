package source

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

var body = []byte(strings.Repeat("0123456789abcdef", 64*1024)) // 1 MiB

func sum(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

func insecure() Options { return Options{AllowInsecure: true, Attempts: 3} }

func download(t *testing.T, url string, opts Options) (Result, error) {
	t.Helper()
	dest := filepath.Join(t.TempDir(), "source")
	return Download(context.Background(), Client(opts), url, dest, opts)
}

func code(err error) string {
	var f *failure.Error
	if errors.As(err, &f) {
		return f.Code
	}
	return ""
}

func TestBlocked(t *testing.T) {
	for addr, want := range map[string]bool{
		"127.0.0.1": true, "10.1.2.3": true, "169.254.169.254": true, "192.168.1.1": true, "100.64.0.1": true,
		"::1": true, "fd00::1": true, "::ffff:10.0.0.1": true, "93.184.216.34": false, "2606:4700::1": false,
	} {
		if got := Blocked(netip.MustParseAddr(addr)); got != want {
			t.Errorf("Blocked(%s) = %v, want %v", addr, got, want)
		}
	}
}

func TestValidateURL(t *testing.T) {
	cases := map[string]bool{
		"https://bucket.example/a.mp4": true, "http://bucket.example/a.mp4": false,
		"https://user:pw@bucket.example/a": false, "file:///etc/passwd": false, "https:///nohost": false,
	}
	for raw, ok := range cases {
		if _, err := ValidateURL(raw, false); (err == nil) != ok {
			t.Errorf("ValidateURL(%q) error = %v", raw, err)
		}
	}
	if _, err := ValidateURL("http://garage:3900/a", true); err != nil {
		t.Errorf("insecure mode should allow http: %v", err)
	}
}

func TestRefusesPrivateAddressesAtConnectTime(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(body) }))
	defer srv.Close()
	// http is allowed here only to reach the test server; the address check must
	// still refuse 127.0.0.1.
	opts := Options{AllowInsecure: false, Attempts: 1}
	dest := filepath.Join(t.TempDir(), "source")
	client := Client(opts)
	_, err := fetchOnce(context.Background(), client, mustURL(t, srv.URL), dest+".part", opts)
	if code(err) != failure.SourceUnreachable || !strings.Contains(err.Error(), "private or reserved") {
		t.Fatalf("expected a refused private address, got %v", err)
	}
}

func TestDownloadsAndHashes(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(body) }))
	defer srv.Close()
	var lastDone int64
	opts := insecure()
	opts.Progress = func(done, _ int64) { lastDone = done }
	result, err := download(t, srv.URL+"/a.mp4", opts)
	if err != nil {
		t.Fatal(err)
	}
	if result.Bytes != int64(len(body)) || result.SHA256 != sum(body) || lastDone != int64(len(body)) {
		t.Fatalf("unexpected result %+v (progress %d)", result, lastDone)
	}
	if _, err := os.Stat(result.Path + ".part"); !os.IsNotExist(err) {
		t.Fatal("the .part file should be renamed into place")
	}
}

// The first response is cut off halfway; the retry must ask for the rest with
// a Range header and append it.
func TestResumesWithRange(t *testing.T) {
	var requests atomic.Int32
	var sawRange atomic.Value
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) == 1 {
			w.Header().Set("Content-Length", strconv.Itoa(len(body)))
			_, _ = w.Write(body[:len(body)/2])
			if hj, ok := w.(http.Hijacker); ok {
				conn, _, _ := hj.Hijack()
				conn.Close()
			}
			return
		}
		rng := r.Header.Get("Range")
		sawRange.Store(rng)
		var start int
		_, _ = fmt.Sscanf(rng, "bytes=%d-", &start)
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, len(body)-1, len(body)))
		w.Header().Set("Content-Length", strconv.Itoa(len(body)-start))
		w.WriteHeader(http.StatusPartialContent)
		_, _ = w.Write(body[start:])
	}))
	defer srv.Close()
	result, err := download(t, srv.URL, insecure())
	if err != nil {
		t.Fatal(err)
	}
	if result.SHA256 != sum(body) || requests.Load() != 2 {
		t.Fatalf("resume failed: %+v after %d requests", result, requests.Load())
	}
	if rng, _ := sawRange.Load().(string); rng == "" || rng == "bytes=0-" {
		t.Fatalf("the retry should resume from the partial size, sent %q", rng)
	}
}

func TestStatusCodes(t *testing.T) {
	cases := []struct {
		status int
		code   string
	}{
		{403, failure.SourceExpired},
		{404, failure.SourceUnreachable},
		{302, failure.SourceUnreachable},
	}
	for _, tc := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			if tc.status == 302 {
				w.Header().Set("Location", "http://169.254.169.254/")
			}
			w.WriteHeader(tc.status)
		}))
		_, err := download(t, srv.URL, insecure())
		srv.Close()
		var f *failure.Error
		if !errors.As(err, &f) || f.Code != tc.code || f.Retryable {
			t.Errorf("%d: expected permanent %s, got %v", tc.status, tc.code, err)
		}
	}
}

func TestServerErrorsAreRetriedThenTransient(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	opts := insecure()
	opts.Attempts = 2
	_, err := download(t, srv.URL, opts)
	var f *failure.Error
	if !errors.As(err, &f) || !f.Retryable || requests.Load() != 2 {
		t.Fatalf("expected a retryable failure after 2 requests, got %v after %d", err, requests.Load())
	}
}

func TestSizeCap(t *testing.T) {
	// Declared too large: refused before any body is read.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(body) }))
	opts := insecure()
	opts.MaxBytes = 1000
	_, err := download(t, srv.URL, opts)
	srv.Close()
	if code(err) != failure.SourceTooLarge {
		t.Fatalf("expected source_too_large, got %v", err)
	}

	// No Content-Length (chunked): the cap applies while streaming.
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		for i := 0; i < 4; i++ {
			_, _ = w.Write(body[:4096])
			w.(http.Flusher).Flush()
		}
	}))
	defer srv.Close()
	opts.MaxBytes = 10000
	_, err = download(t, srv.URL, opts)
	if code(err) != failure.SourceTooLarge {
		t.Fatalf("expected source_too_large while streaming, got %v", err)
	}
}

func TestParseContentRange(t *testing.T) {
	start, size, ok := parseContentRange("bytes 100-999/1000")
	if !ok || start != 100 || size != 1000 {
		t.Fatalf("got %d %d %v", start, size, ok)
	}
	if _, _, ok := parseContentRange("bytes */1000"); ok {
		t.Fatal("unsatisfied range should not parse")
	}
}

func mustURL(t *testing.T, raw string) *url.URL {
	t.Helper()
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestErrorsNeverCarryTheSourceURL(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	addr := srv.URL
	srv.Close() // connection refused from now on
	opts := insecure()
	opts.Attempts = 1
	_, err := download(t, addr+"/a.mp4?X-Amz-Signature=supersecret", opts)
	if err == nil || strings.Contains(err.Error(), "supersecret") || strings.Contains(err.Error(), "X-Amz") {
		t.Fatalf("error leaks the presigned URL: %v", err)
	}
}
