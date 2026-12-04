// Command worker-agent is the engine's pull-based worker. It claims work items
// from the engine API over HTTPS and runs ffmpeg and Whisper locally. It has no
// database access and accepts no inbound connections.
package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/scervera/media-encoding-engine/worker/internal/config"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
	"github.com/scervera/media-encoding-engine/worker/internal/runner"
)

// version is set at build time: -ldflags "-X main.version=v0.1.0".
var version = "dev"

func main() {
	showVersion := flag.Bool("version", false, "print the agent version and exit")
	flag.Parse()
	if *showVersion {
		fmt.Printf("worker-agent %s (protocol %d)\n", version, protocol.Version)
		return
	}

	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: logLevel()}))
	cfg, err := config.FromEnv(os.Getenv)
	if err != nil {
		log.Error("invalid configuration", "error", err)
		os.Exit(2)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	r := &runner.Runner{
		Client:       protocol.NewClient(cfg.EngineAPIURL, cfg.WorkerToken, version, nil),
		Capabilities: runner.DetectCapabilities(version, cfg.MaxConcurrentEncodes),
		PingInterval: cfg.PingInterval,
		Log:          log,
	}
	log.Info("worker starting", "version", version, "engine", cfg.EngineAPIURL, "protocol", protocol.Version)
	if err := r.Run(ctx); err != nil {
		os.Exit(1)
	}
}

func logLevel() slog.Level {
	if os.Getenv("LOG_LEVEL") == "debug" {
		return slog.LevelDebug
	}
	return slog.LevelInfo
}
