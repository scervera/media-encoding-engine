package runner

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"sync/atomic"
	"testing"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

type fakePinger struct {
	calls atomic.Int32
	err   error
}

func (f *fakePinger) Ping(context.Context, protocol.Capabilities) (protocol.PingResponse, error) {
	f.calls.Add(1)
	return protocol.PingResponse{Worker: "wkr_1"}, f.err
}

func newRunner(p Pinger) *Runner {
	return &Runner{Client: p, PingInterval: 5 * time.Millisecond, Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
}

func TestRunPingsUntilCanceled(t *testing.T) {
	p := &fakePinger{}
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	defer cancel()
	if err := newRunner(p).Run(ctx); err != nil {
		t.Fatalf("run: %v", err)
	}
	if p.calls.Load() < 2 {
		t.Fatalf("expected repeated pings, got %d", p.calls.Load())
	}
}

func TestRunKeepsGoingOnTransientErrors(t *testing.T) {
	p := &fakePinger{err: &protocol.APIError{Status: 503, Code: "http_error"}}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if err := newRunner(p).Run(ctx); err != nil {
		t.Fatalf("transient errors should not stop the agent: %v", err)
	}
}

func TestRunStopsWhenRejected(t *testing.T) {
	p := &fakePinger{err: &protocol.APIError{Status: 401, Code: "unauthorized"}}
	err := newRunner(p).Run(context.Background())
	var apiErr *protocol.APIError
	if !errors.As(err, &apiErr) || apiErr.Status != 401 {
		t.Fatalf("expected the 401 to stop the agent, got %v", err)
	}
}
