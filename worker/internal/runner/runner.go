// Package runner is the agent's main loop. In M0 it only sends idle heartbeats;
// M1 adds the claim / heartbeat / complete loop for work items.
package runner

import (
	"context"
	"errors"
	"log/slog"
	"runtime"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
)

// Pinger is the part of the protocol client the runner needs.
type Pinger interface {
	Ping(ctx context.Context, caps protocol.Capabilities) (protocol.PingResponse, error)
}

// Runner drives the agent until its context is canceled.
type Runner struct {
	Client       Pinger
	Capabilities protocol.Capabilities
	PingInterval time.Duration
	Log          *slog.Logger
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

// Run pings the engine every PingInterval until ctx is canceled. Errors are
// logged and retried; an unauthorized or unsupported-protocol answer stops the
// agent, because retrying cannot fix it.
func (r *Runner) Run(ctx context.Context) error {
	ticker := time.NewTicker(r.PingInterval)
	defer ticker.Stop()
	for {
		if err := r.pingOnce(ctx); err != nil {
			return err
		}
		select {
		case <-ctx.Done():
			r.Log.Info("worker stopping")
			return nil
		case <-ticker.C:
		}
	}
}

func (r *Runner) pingOnce(ctx context.Context) error {
	resp, err := r.Client.Ping(ctx, r.Capabilities)
	if err == nil {
		r.Log.Debug("ping ok", "worker", resp.Worker, "server_time", resp.ServerTime)
		return nil
	}
	if ctx.Err() != nil {
		return nil
	}
	var apiErr *protocol.APIError
	if errors.As(err, &apiErr) && !apiErr.Retryable() {
		r.Log.Error("engine rejected the worker; stopping", "status", apiErr.Status, "code", apiErr.Code)
		return err
	}
	r.Log.Warn("ping failed; will retry", "error", err)
	return nil
}
