package runner

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"sync"
	"testing"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

type call struct {
	kind      string
	code      string
	retryable bool
	progress  float64
}

type fakeClient struct {
	mu           sync.Mutex
	items        []*protocol.WorkItem
	calls        []call
	pingErr      error
	claimErr     error
	heartbeatErr error
	// heartbeatErrAfter lets the first N heartbeats (the acknowledgement) succeed.
	heartbeatErrAfter int
	heartbeats        int
}

func (f *fakeClient) Ping(context.Context, protocol.Capabilities) (protocol.PingResponse, error) {
	return protocol.PingResponse{Worker: "wkr_1"}, f.pingErr
}

func (f *fakeClient) Claim(ctx context.Context, _ protocol.Capabilities, _ []string, _ time.Duration) (*protocol.WorkItem, error) {
	f.mu.Lock()
	if f.claimErr != nil {
		f.mu.Unlock()
		return nil, f.claimErr
	}
	if len(f.items) > 0 {
		item := f.items[0]
		f.items = f.items[1:]
		f.mu.Unlock()
		return item, nil
	}
	f.mu.Unlock()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-time.After(5 * time.Millisecond):
		return nil, nil
	}
}

func (f *fakeClient) record(c call) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, c)
}

func (f *fakeClient) Heartbeat(_ context.Context, _ *protocol.WorkItem, progress float64) error {
	f.record(call{kind: "heartbeat", progress: progress})
	f.mu.Lock()
	defer f.mu.Unlock()
	f.heartbeats++
	if f.heartbeats <= f.heartbeatErrAfter {
		return nil
	}
	return f.heartbeatErr
}

func (f *fakeClient) Complete(context.Context, *protocol.WorkItem, any) error {
	f.record(call{kind: "complete"})
	return nil
}

func (f *fakeClient) Fail(_ context.Context, _ *protocol.WorkItem, code, _ string, retryable bool) error {
	f.record(call{kind: "fail", code: code, retryable: retryable})
	return nil
}

func (f *fakeClient) final() []call {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []call
	for _, c := range f.calls {
		if c.kind != "heartbeat" {
			out = append(out, c)
		}
	}
	return out
}

type execFunc func(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error)

func (e execFunc) Run(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error) {
	return e(ctx, item, report)
}

func item(stage string) *protocol.WorkItem {
	return &protocol.WorkItem{ID: 1, Stage: stage, LeaseToken: "lt", HeartbeatIntervalSeconds: 1}
}

func runUntil(t *testing.T, r *Runner, client *fakeClient, done func([]call) bool) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	finished := make(chan error, 1)
	go func() { finished <- r.Run(ctx) }()
	deadline := time.After(5 * time.Second)
	for !done(client.final()) {
		select {
		case <-deadline:
			cancel()
			t.Fatalf("timed out; calls: %+v", client.final())
		case <-time.After(5 * time.Millisecond):
		}
	}
	cancel()
	if err := <-finished; err != nil {
		t.Fatalf("run: %v", err)
	}
}

func newRunner(client *fakeClient, exec Executor) *Runner {
	return &Runner{
		Client: client, Executor: exec, Lanes: []Lane{{Slots: 1}}, ClaimWait: time.Millisecond,
		Capabilities: func() protocol.Capabilities { return protocol.Capabilities{} },
		Log:          slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
}

func TestCompletesASuccessfulItem(t *testing.T) {
	client := &fakeClient{items: []*protocol.WorkItem{item("fetch")}}
	r := newRunner(client, execFunc(func(context.Context, *protocol.WorkItem, func(float64)) (any, error) {
		return map[string]any{"bytes": 1}, nil
	}))
	runUntil(t, r, client, func(c []call) bool { return len(c) == 1 })
	if got := client.final(); got[0].kind != "complete" {
		t.Fatalf("expected complete, got %+v", got)
	}
}

func TestReportsTheFailureCode(t *testing.T) {
	client := &fakeClient{items: []*protocol.WorkItem{item("fetch"), item("encode")}}
	n := 0
	r := newRunner(client, execFunc(func(context.Context, *protocol.WorkItem, func(float64)) (any, error) {
		n++
		if n == 1 {
			return nil, failure.Permanent(failure.SourceExpired, "403")
		}
		return nil, errors.New("unclassified")
	}))
	runUntil(t, r, client, func(c []call) bool { return len(c) == 2 })
	got := client.final()
	if got[0] != (call{kind: "fail", code: "source_expired", retryable: false}) ||
		got[1] != (call{kind: "fail", code: "encode_failed", retryable: true}) {
		t.Fatalf("unexpected failures: %+v", got)
	}
}

func TestHeartbeatsCarryProgressAndALostLeaseAbandonsTheItem(t *testing.T) {
	client := &fakeClient{items: []*protocol.WorkItem{item("encode")}, heartbeatErrAfter: 1,
		heartbeatErr: &protocol.APIError{Status: 409, Code: "lease_lost"}}
	canceled := make(chan struct{})
	r := newRunner(client, execFunc(func(ctx context.Context, _ *protocol.WorkItem, report func(float64)) (any, error) {
		report(42)
		<-ctx.Done()
		close(canceled)
		return nil, ctx.Err()
	}))
	runUntil(t, r, client, func([]call) bool {
		select {
		case <-canceled:
			return true
		default:
			return false
		}
	})
	time.Sleep(20 * time.Millisecond)
	if got := client.final(); len(got) != 0 {
		t.Fatalf("a lost lease must not be completed or failed: %+v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if client.calls[0].progress != 0 || client.calls[1].progress != 42 {
		t.Fatalf("acknowledgement then a heartbeat with progress expected, got %+v", client.calls)
	}
}

func TestShutdownGivesTheItemBack(t *testing.T) {
	client := &fakeClient{items: []*protocol.WorkItem{item("encode")}}
	started := make(chan struct{})
	r := newRunner(client, execFunc(func(ctx context.Context, _ *protocol.WorkItem, _ func(float64)) (any, error) {
		close(started)
		<-ctx.Done()
		return nil, ctx.Err()
	}))
	ctx, cancel := context.WithCancel(context.Background())
	finished := make(chan error, 1)
	go func() { finished <- r.Run(ctx) }()
	<-started
	cancel()
	if err := <-finished; err != nil {
		t.Fatal(err)
	}
	if got := client.final(); len(got) != 1 || got[0].code != failure.WorkerShutdown || !got[0].retryable {
		t.Fatalf("expected a retryable worker_shutdown, got %+v", got)
	}
}

func TestTimeoutIsReportedAsStageTimeout(t *testing.T) {
	client := &fakeClient{items: []*protocol.WorkItem{item("encode")}}
	r := newRunner(client, execFunc(func(ctx context.Context, _ *protocol.WorkItem, _ func(float64)) (any, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}))
	r.Timeout = func(*protocol.WorkItem) time.Duration { return 10 * time.Millisecond }
	runUntil(t, r, client, func(c []call) bool { return len(c) == 1 })
	if got := client.final(); got[0].code != failure.StageTimeout || !got[0].retryable {
		t.Fatalf("expected stage_timeout, got %+v", got)
	}
}

func TestRejectionStopsTheAgent(t *testing.T) {
	client := &fakeClient{pingErr: &protocol.APIError{Status: 401, Code: "unauthorized"}}
	if err := newRunner(client, nil).Run(context.Background()); !errors.Is(err, ErrRejected) {
		t.Fatalf("expected ErrRejected, got %v", err)
	}
	client = &fakeClient{claimErr: &protocol.APIError{Status: 426, Code: "unsupported_protocol_version"}}
	if err := newRunner(client, nil).Run(context.Background()); !errors.Is(err, ErrRejected) {
		t.Fatalf("a 426 on claim should stop the agent, got %v", err)
	}
}

func TestAcknowledgesBeforeRunningAndSkipsALostClaim(t *testing.T) {
	client := &fakeClient{items: []*protocol.WorkItem{item("fetch")}}
	var heartbeatsBeforeRun int
	r := newRunner(client, execFunc(func(context.Context, *protocol.WorkItem, func(float64)) (any, error) {
		client.mu.Lock()
		heartbeatsBeforeRun = len(client.calls)
		client.mu.Unlock()
		return nil, nil
	}))
	runUntil(t, r, client, func(c []call) bool { return len(c) == 1 })
	if heartbeatsBeforeRun != 1 {
		t.Fatalf("expected one acknowledgement heartbeat before the stage ran, got %d", heartbeatsBeforeRun)
	}

	client = &fakeClient{items: []*protocol.WorkItem{item("fetch")}, heartbeatErr: &protocol.APIError{Status: 409}}
	ran := false
	r = newRunner(client, execFunc(func(context.Context, *protocol.WorkItem, func(float64)) (any, error) {
		ran = true
		return nil, nil
	}))
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_ = r.Run(ctx)
	if ran || len(client.final()) != 0 {
		t.Fatalf("a claim whose lease is already gone must not run (ran=%v, calls=%+v)", ran, client.final())
	}
}
