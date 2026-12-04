// Package runner is the agent's main loop: claim a work item, run it while a
// heartbeat keeps the lease, then complete or fail it (build spec: "Worker
// agents and the work protocol").
package runner

import (
	"context"
	"errors"
	"log/slog"
	"math"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/failure"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

// Client is the part of the protocol client the runner needs.
type Client interface {
	Ping(ctx context.Context, caps protocol.Capabilities) (protocol.PingResponse, error)
	Claim(ctx context.Context, caps protocol.Capabilities, wait time.Duration) (*protocol.WorkItem, error)
	Heartbeat(ctx context.Context, item *protocol.WorkItem, progress float64) error
	Complete(ctx context.Context, item *protocol.WorkItem, result any) error
	Fail(ctx context.Context, item *protocol.WorkItem, code, message string, retryable bool) error
}

// Executor runs one work item. report takes progress from 0 to 100.
type Executor interface {
	Run(ctx context.Context, item *protocol.WorkItem, report func(float64)) (any, error)
}

// Runner drives the agent until its context is canceled.
type Runner struct {
	Client       Client
	Executor     Executor
	Capabilities protocol.Capabilities
	// Slots is how many items run at once (MAX_CONCURRENT_ENCODES).
	Slots int
	// ClaimWait is how long each claim long-polls.
	ClaimWait time.Duration
	// Timeout returns an item's time limit.
	Timeout func(*protocol.WorkItem) time.Duration
	// AfterItem runs after every item (housekeeping such as pruning caches).
	AfterItem func()
	Log       *slog.Logger
}

// DetectCapabilities reports what this host can do. M2 adds VideoToolbox and
// Metal detection on macOS.
func DetectCapabilities(agentVersion string, maxConcurrentEncodes int) protocol.Capabilities {
	return protocol.Capabilities{
		Cores:                runtime.NumCPU(),
		MaxConcurrentEncodes: maxConcurrentEncodes,
		OS:                   runtime.GOOS,
		Arch:                 runtime.GOARCH,
		AgentVersion:         agentVersion,
	}
}

// ErrRejected means the engine refused the worker (bad token or protocol version).
var ErrRejected = errors.New("engine rejected the worker")

// Run checks in with the engine, then runs Slots claim loops until ctx is
// canceled. In-flight items are given back as retryable failures on shutdown.
func (r *Runner) Run(ctx context.Context) error {
	if err := r.checkIn(ctx); err != nil {
		return err
	}
	slots := max(r.Slots, 1)
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	var wg sync.WaitGroup
	for slot := range slots {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := r.loop(ctx, slot); err != nil {
				cancel(err)
			}
		}()
	}
	wg.Wait()
	if cause := context.Cause(ctx); errors.Is(cause, ErrRejected) {
		return cause
	}
	r.Log.Info("worker stopped")
	return nil
}

// checkIn pings until the engine answers, so a bad token stops the agent at once.
func (r *Runner) checkIn(ctx context.Context) error {
	delay := time.Second
	for {
		resp, err := r.Client.Ping(ctx, r.Capabilities)
		if err == nil {
			r.Log.Info("checked in", "worker", resp.Worker)
			return nil
		}
		if protocol.IsFatal(err) {
			r.Log.Error("engine rejected the worker; stopping", "error", err)
			return errors.Join(ErrRejected, err)
		}
		r.Log.Warn("engine unreachable; retrying", "error", err, "in", delay)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(delay):
		}
		delay = min(delay*2, 30*time.Second)
	}
}

func (r *Runner) loop(ctx context.Context, slot int) error {
	log := r.Log.With("slot", slot)
	delay := time.Second
	for ctx.Err() == nil {
		item, err := r.Client.Claim(ctx, r.Capabilities, r.claimWait())
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			if protocol.IsFatal(err) {
				log.Error("engine rejected the worker; stopping", "error", err)
				return errors.Join(ErrRejected, err)
			}
			log.Warn("claim failed; backing off", "error", err, "in", delay)
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(delay):
			}
			delay = min(delay*2, 30*time.Second)
			continue
		}
		delay = time.Second
		if item == nil {
			continue
		}
		r.process(ctx, item, log)
		if r.AfterItem != nil {
			r.AfterItem()
		}
	}
	return nil
}

func (r *Runner) claimWait() time.Duration {
	if r.ClaimWait <= 0 {
		return protocol.MaxClaimWait
	}
	return r.ClaimWait
}

// process runs one item with a heartbeat. A lost lease cancels the work and
// nothing is reported: the engine has already moved the item on.
func (r *Runner) process(ctx context.Context, item *protocol.WorkItem, log *slog.Logger) {
	log = log.With("item", item.ID, "stage", item.Stage, "rung", item.Rung, "attempt", item.Attempt)
	log.Info("claimed work item")

	// Acknowledge at once. The engine gives a claimed item a short lease until
	// this first heartbeat, so a claim answer that never reached a live worker
	// goes back to the queue quickly.
	ackCtx, cancelAck := context.WithTimeout(context.Background(), 15*time.Second)
	err := r.Client.Heartbeat(ackCtx, item, 0)
	cancelAck()
	if protocol.IsLeaseLost(err) {
		log.Warn("lease already gone before the item started; skipping it")
		return
	}
	if err != nil {
		log.Warn("acknowledgement failed; continuing, the next heartbeat may still hold the lease", "error", err)
	}

	timeout := 2 * time.Hour
	if r.Timeout != nil {
		timeout = r.Timeout(item)
	}
	// The item's context is separate from the agent's so shutdown can be told
	// apart from a timeout or a lost lease.
	workCtx, cancelWork := context.WithTimeout(context.WithoutCancel(ctx), timeout)
	defer cancelWork()
	stopOnShutdown := context.AfterFunc(ctx, cancelWork)
	defer stopOnShutdown()

	var progress atomic.Uint64
	progress.Store(math.Float64bits(0))
	report := func(p float64) { progress.Store(math.Float64bits(math.Max(0, math.Min(100, p)))) }

	var leaseLost atomic.Bool
	heartbeatDone := make(chan struct{})
	go func() {
		defer close(heartbeatDone)
		ticker := time.NewTicker(item.HeartbeatInterval())
		defer ticker.Stop()
		for {
			select {
			case <-workCtx.Done():
				return
			case <-ticker.C:
				hbCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
				err := r.Client.Heartbeat(hbCtx, item, math.Float64frombits(progress.Load()))
				cancel()
				if protocol.IsLeaseLost(err) {
					log.Warn("lease lost; abandoning the item")
					leaseLost.Store(true)
					cancelWork()
					return
				}
				if err != nil {
					// The lease outlives several missed heartbeats; keep going.
					log.Warn("heartbeat failed", "error", err)
				}
			}
		}
	}()

	started := time.Now()
	result, err := r.Executor.Run(workCtx, item, report)
	cancelWork()
	<-heartbeatDone
	if leaseLost.Load() {
		return
	}

	// Report on a fresh context so shutdown does not drop the answer.
	reportCtx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err == nil {
		if err := r.Client.Complete(reportCtx, item, result); err != nil {
			log.Error("complete failed", "error", err)
			return
		}
		log.Info("work item completed", "seconds", time.Since(started).Round(time.Millisecond).Seconds())
		return
	}

	f := classify(err, item, ctx, workCtx)
	log.Warn("work item failed", "code", f.Code, "retryable", f.Retryable, "error", err)
	if err := r.Client.Fail(reportCtx, item, f.Code, f.Error(), f.Retryable); err != nil && !protocol.IsLeaseLost(err) {
		log.Error("fail report failed", "error", err)
	}
}

func classify(err error, item *protocol.WorkItem, agentCtx, workCtx context.Context) *failure.Error {
	switch {
	case agentCtx.Err() != nil:
		return &failure.Error{Code: failure.WorkerShutdown, Message: "the worker is shutting down", Retryable: true}
	case errors.Is(workCtx.Err(), context.DeadlineExceeded):
		return &failure.Error{Code: failure.StageTimeout, Message: "the stage ran past its time limit", Retryable: true}
	}
	fallback := failure.EncodeFailed
	if item.Stage == "fetch" {
		fallback = failure.SourceUnreachable
	}
	return failure.Classify(err, fallback)
}
