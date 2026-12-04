// Command worker-agent is the engine's pull-based worker. It claims work items
// from the engine API over HTTPS and runs ffmpeg (and, from M4, Whisper)
// locally. It has no database access and accepts no inbound connections.
package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/scervera/media-encoding-engine/worker/internal/config"
	"github.com/scervera/media-encoding-engine/worker/internal/media"
	"github.com/scervera/media-encoding-engine/worker/internal/protocol"
	"github.com/scervera/media-encoding-engine/worker/internal/runner"
	"github.com/scervera/media-encoding-engine/worker/internal/source"
	"github.com/scervera/media-encoding-engine/worker/internal/stages"
	"github.com/scervera/media-encoding-engine/worker/internal/storage"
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
	if err := os.MkdirAll(filepath.Join(cfg.ScratchDir, "sources"), 0o700); err != nil {
		log.Error("scratch directory is not writable", "dir", cfg.ScratchDir, "error", err)
		os.Exit(2)
	}
	if cfg.AllowInsecureSourceURLs {
		log.Warn("ALLOW_INSECURE_SOURCE_URLS is on: http and private source addresses are allowed (dev/CI only)")
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	sourceOpts := source.Options{
		AllowInsecure: cfg.AllowInsecureSourceURLs, MaxBytes: cfg.MaxSourceBytes, DiskFactor: 3, Attempts: 3,
	}
	executor := &stages.Runner{
		Tools: media.Tools{FFmpeg: cfg.FFmpegPath, FFprobe: cfg.FFprobePath},
		Store: storage.New(storage.Config{
			Endpoint: cfg.S3Endpoint, Region: cfg.S3Region, Bucket: cfg.OutputBucket,
			AccessKeyID: cfg.R2AccessKeyID, SecretAccessKey: cfg.R2SecretAccessKey, ForcePathStyle: cfg.S3ForcePathStyle,
		}),
		ScratchDir: cfg.ScratchDir,
		Source:     sourceOpts,
		HTTP:       source.Client(sourceOpts),
		Loudness: media.Loudness{
			Disabled: cfg.LoudnormDisabled, I: cfg.LoudnormI, TP: cfg.LoudnormTP, LRA: cfg.LoudnormLRA,
		},
		Log: log,
	}
	executor.PruneSources(cfg.SourceCacheTTL)

	r := &runner.Runner{
		Client:       protocol.NewClient(cfg.EngineAPIURL, cfg.WorkerToken, version, nil),
		Executor:     executor,
		Capabilities: runner.DetectCapabilities(version, cfg.MaxConcurrentEncodes),
		Slots:        cfg.MaxConcurrentEncodes,
		Timeout:      stages.Timeout,
		AfterItem:    func() { executor.PruneSources(cfg.SourceCacheTTL) },
		Log:          log,
	}
	log.Info("worker starting", "version", version, "engine", cfg.EngineAPIURL, "protocol", protocol.Version,
		"slots", r.Slots, "bucket", cfg.OutputBucket)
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
