// Package source downloads a video's source from its presigned URL (build spec:
// "Security"): https only, every resolved address checked at connect time so DNS
// cannot change between check and use, no redirects, a size cap enforced while
// streaming, Range resume after a dropped connection, and a free-disk check.
package source

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
)

// Options controls a download.
type Options struct {
	// AllowInsecure permits http and private addresses. Dev and CI only, so
	// sources can come from Garage on the Compose network.
	AllowInsecure bool
	// MaxBytes is the largest source accepted. 0 means no limit.
	MaxBytes int64
	// DiskFactor is how many times the source size must be free on disk before
	// downloading (room for the source plus encoded output).
	DiskFactor float64
	// Attempts is how many times to resume a dropped transfer within one call.
	Attempts int
	// Progress, if set, receives bytes downloaded and the total (0 if unknown).
	Progress func(done, total int64)
	// Resolver and Dial are for tests.
	Resolver *net.Resolver
}

// Result describes a downloaded source.
type Result struct {
	Path   string
	Bytes  int64
	SHA256 string
}

var blockedPrefixes = mustPrefixes(
	"0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
	"192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
	"203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
	"::/128", "::1/128", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "2001::/32", "2001:db8::/32", "2002::/16", "fc00::/7", "fe80::/10", "ff00::/8",
)

func mustPrefixes(values ...string) []netip.Prefix {
	out := make([]netip.Prefix, len(values))
	for i, v := range values {
		out[i] = netip.MustParsePrefix(v)
	}
	return out
}

// Blocked reports whether addr is private, loopback, link-local, reserved or
// otherwise not a public unicast address.
func Blocked(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() {
		return true
	}
	for _, p := range blockedPrefixes {
		if p.Contains(addr) {
			return true
		}
	}
	return false
}

// ValidateURL checks the scheme and shape of a source URL.
func ValidateURL(raw string, allowInsecure bool) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return nil, failure.Permanent(failure.SourceUnreachable, "source_url is not a valid URL")
	}
	switch {
	case u.Scheme == "https":
	case u.Scheme == "http" && allowInsecure:
	default:
		return nil, failure.Permanent(failure.SourceUnreachable, "source_url must use https")
	}
	if u.Hostname() == "" {
		return nil, failure.Permanent(failure.SourceUnreachable, "source_url has no host")
	}
	if u.User != nil {
		return nil, failure.Permanent(failure.SourceUnreachable, "source_url must not carry credentials")
	}
	return u, nil
}

// Client returns an HTTP client that refuses redirects and, unless insecure
// sources are allowed, connects only to public addresses. It never uses a proxy:
// the address check must apply to the connection that carries the request.
func Client(opts Options) *http.Client {
	resolver := opts.Resolver
	if resolver == nil {
		resolver = net.DefaultResolver
	}
	dialer := &net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}
	dial := func(ctx context.Context, network, address string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return nil, err
		}
		addrs, err := resolver.LookupNetIP(ctx, "ip", host)
		if err != nil {
			return nil, err
		}
		if len(addrs) == 0 {
			return nil, fmt.Errorf("%s does not resolve", host)
		}
		var lastErr error
		for _, addr := range addrs {
			if !opts.AllowInsecure && Blocked(addr) {
				return nil, &blockedError{host: host, addr: addr}
			}
		}
		for _, addr := range addrs {
			conn, err := dialer.DialContext(ctx, network, net.JoinHostPort(addr.Unmap().String(), port))
			if err == nil {
				return conn, nil
			}
			lastErr = err
		}
		return nil, lastErr
	}
	transport := &http.Transport{
		Proxy:                 nil,
		DialContext:           dial,
		ForceAttemptHTTP2:     true,
		TLSHandshakeTimeout:   15 * time.Second,
		ResponseHeaderTimeout: 60 * time.Second,
		IdleConnTimeout:       90 * time.Second,
		MaxIdleConns:          4,
	}
	return &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

type blockedError struct {
	host string
	addr netip.Addr
}

func (e *blockedError) Error() string {
	return fmt.Sprintf("%s resolves to a private or reserved address (%s)", e.host, e.addr)
}

// Download fetches rawURL into dest, resuming a partial download left at
// dest+".part" by an earlier attempt, and returns its size and SHA-256.
func Download(ctx context.Context, client *http.Client, rawURL, dest string, opts Options) (Result, error) {
	u, err := ValidateURL(rawURL, opts.AllowInsecure)
	if err != nil {
		return Result{}, err
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o700); err != nil {
		return Result{}, failure.Transient(failure.DiskPressure, err, "create source directory")
	}
	attempts := opts.Attempts
	if attempts < 1 {
		attempts = 3
	}
	part := dest + ".part"
	var lastErr error
	for attempt := 1; attempt <= attempts; attempt++ {
		done, err := fetchOnce(ctx, client, u, part, opts)
		if err == nil && done {
			break
		}
		lastErr = err
		var f *failure.Error
		if ctx.Err() != nil || (errors.As(err, &f) && !f.Retryable) {
			return Result{}, err
		}
		if attempt == attempts {
			return Result{}, lastErr
		}
		select {
		case <-ctx.Done():
			return Result{}, ctx.Err()
		case <-time.After(time.Duration(attempt) * 2 * time.Second):
		}
	}
	sum, size, err := HashFile(part)
	if err != nil {
		return Result{}, failure.Transient(failure.DiskPressure, err, "hash source")
	}
	if err := os.Rename(part, dest); err != nil {
		return Result{}, failure.Transient(failure.DiskPressure, err, "move source into place")
	}
	return Result{Path: dest, Bytes: size, SHA256: sum}, nil
}

// fetchOnce makes one request, appending to part when the server honors a Range.
// It returns true when the whole body was received.
func fetchOnce(ctx context.Context, client *http.Client, u *url.URL, part string, opts Options) (bool, error) {
	var offset int64
	if info, err := os.Stat(part); err == nil {
		offset = info.Size()
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return false, failure.Permanent(failure.SourceUnreachable, "build request")
	}
	req.Header.Set("User-Agent", "media-engine-worker")
	if offset > 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
	}
	resp, err := client.Do(req)
	if err != nil {
		var blocked *blockedError
		if errors.As(err, &blocked) {
			return false, failure.Permanent(failure.SourceUnreachable, "%s", blocked.Error())
		}
		return false, failure.Transient(failure.SourceUnreachable, withoutURL(err), "request source")
	}
	defer resp.Body.Close()

	total := int64(-1)
	flags := os.O_CREATE | os.O_WRONLY
	switch resp.StatusCode {
	case http.StatusOK:
		flags |= os.O_TRUNC
		offset = 0
		total = resp.ContentLength
	case http.StatusPartialContent:
		if start, size, ok := parseContentRange(resp.Header.Get("Content-Range")); ok && start == offset {
			flags |= os.O_APPEND
			total = size
		} else {
			_ = os.Remove(part)
			return false, failure.Transient(failure.SourceUnreachable, nil, "unexpected Content-Range %q", resp.Header.Get("Content-Range"))
		}
	case http.StatusRequestedRangeNotSatisfiable:
		// The part file is already complete, or stale; start over.
		_ = os.Remove(part)
		return false, failure.Transient(failure.SourceUnreachable, nil, "range not satisfiable; restarting")
	default:
		return false, statusFailure(resp.StatusCode)
	}

	if total >= 0 {
		if opts.MaxBytes > 0 && total > opts.MaxBytes {
			return false, failure.Permanent(failure.SourceTooLarge, "source is %d bytes; the limit is %d", total, opts.MaxBytes)
		}
		if err := checkDisk(filepath.Dir(part), total-offset, opts.DiskFactor); err != nil {
			return false, err
		}
	}

	file, err := os.OpenFile(part, flags, 0o600)
	if err != nil {
		return false, failure.Transient(failure.DiskPressure, err, "open source file")
	}
	defer file.Close()

	limit := int64(-1)
	if opts.MaxBytes > 0 {
		limit = opts.MaxBytes - offset
	}
	written, err := copyWithProgress(file, resp.Body, limit, func(n int64) {
		if opts.Progress != nil {
			opts.Progress(offset+n, max(total, 0))
		}
	})
	if errors.Is(err, errTooLarge) {
		_ = os.Remove(part)
		return false, failure.Permanent(failure.SourceTooLarge, "source exceeds %d bytes", opts.MaxBytes)
	}
	if err != nil {
		if errors.Is(err, syscall.ENOSPC) {
			return false, failure.Transient(failure.DiskPressure, err, "disk full while downloading")
		}
		return false, failure.Transient(failure.SourceUnreachable, err, "download interrupted after %d bytes", offset+written)
	}
	if total >= 0 && offset+written != total {
		return false, failure.Transient(failure.SourceUnreachable, nil, "short body: %d of %d bytes", offset+written, total)
	}
	return true, nil
}

// withoutURL drops the request URL that net/http puts in its errors: a
// presigned source URL carries a signature and must not reach logs or the
// engine's error messages.
func withoutURL(err error) error {
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		return fmt.Errorf("%s: %w", urlErr.Op, urlErr.Err)
	}
	return err
}

func statusFailure(status int) error {
	switch {
	case status == http.StatusForbidden:
		// A presigned URL that has expired answers 403.
		return failure.Permanent(failure.SourceExpired, "source answered 403; the presigned URL has probably expired")
	case status == http.StatusNotFound || status == http.StatusGone || status == http.StatusUnauthorized:
		return failure.Permanent(failure.SourceUnreachable, "source answered %d", status)
	case status >= 300 && status < 400:
		return failure.Permanent(failure.SourceUnreachable, "source answered a redirect (%d); redirects are not followed", status)
	case status == http.StatusTooManyRequests || status >= 500:
		return failure.Transient(failure.SourceUnreachable, nil, "source answered %d", status)
	default:
		return failure.Permanent(failure.SourceUnreachable, "source answered %d", status)
	}
}

func parseContentRange(value string) (start, size int64, ok bool) {
	// bytes 100-999/1000
	value = strings.TrimPrefix(value, "bytes ")
	dash := strings.IndexByte(value, '-')
	slash := strings.IndexByte(value, '/')
	if dash < 0 || slash < dash {
		return 0, 0, false
	}
	start, err1 := strconv.ParseInt(value[:dash], 10, 64)
	size, err2 := strconv.ParseInt(value[slash+1:], 10, 64)
	if err1 != nil || err2 != nil {
		return 0, 0, false
	}
	return start, size, true
}

var errTooLarge = errors.New("body exceeds the size limit")

func copyWithProgress(dst io.Writer, src io.Reader, limit int64, progress func(int64)) (int64, error) {
	buf := make([]byte, 1<<20)
	var written int64
	lastReport := time.Time{}
	for {
		n, readErr := src.Read(buf)
		if n > 0 {
			if limit >= 0 && written+int64(n) > limit {
				return written, errTooLarge
			}
			if _, err := dst.Write(buf[:n]); err != nil {
				return written, err
			}
			written += int64(n)
			if time.Since(lastReport) > time.Second {
				progress(written)
				lastReport = time.Now()
			}
		}
		if readErr == io.EOF {
			progress(written)
			return written, nil
		}
		if readErr != nil {
			return written, readErr
		}
	}
}

func checkDisk(dir string, need int64, factor float64) error {
	if factor <= 0 || need <= 0 {
		return nil
	}
	free, err := FreeBytes(dir)
	if err != nil {
		return nil // best effort; the write will fail loudly if the disk fills
	}
	required := uint64(float64(need) * factor)
	if free < required {
		return failure.Transient(failure.DiskPressure, nil, "need %d free bytes, have %d", required, free)
	}
	return nil
}

// FreeBytes reports the space available to this user on dir's filesystem.
func FreeBytes(dir string) (uint64, error) {
	free, _, err := DiskBytes(dir)
	return free, err
}

// DiskBytes returns the space available to the agent on dir's file system, and
// the file system's size. The engine alerts when the first falls below a share
// of the second.
func DiskBytes(dir string) (free, total uint64, err error) {
	var stat syscall.Statfs_t
	if err := syscall.Statfs(dir, &stat); err != nil {
		return 0, 0, err
	}
	return stat.Bavail * uint64(stat.Bsize), stat.Blocks * uint64(stat.Bsize), nil
}

// HashFile returns a file's SHA-256 (hex) and size.
func HashFile(path string) (string, int64, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer file.Close()
	hash := sha256.New()
	n, err := io.Copy(hash, file)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(hash.Sum(nil)), n, nil
}
