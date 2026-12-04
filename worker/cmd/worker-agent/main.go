// Command worker-agent is the engine's pull-based worker. It claims work items
// from the engine API over HTTPS and runs ffmpeg (and, from M4, Whisper)
// locally. It has no database access and accepts no inbound connections.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"syscall"

	"github.com/scervera/media-encoding-engine/worker/internal/config"
	"github.com/scervera/media-encoding-engine/worker/internal/logfile"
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
	showCapabilities := flag.Bool("capabilities", false, "detect what this host can do, print it as JSON and exit")
	flag.Parse()
	if *showVersion {
		fmt.Printf("worker-agent %s (protocol %d)\n", version, protocol.Version)
		return
	}

	cfg, err := config.FromEnv(os.Getenv)
	if *showCapabilities { // needs no engine or storage settings
		_ = json.NewEncoder(os.Stdout).Encode(detectCapabilities(context.Background(), cfg)())
		return
	}
	var output io.Writer = os.Stdout
	if cfg.LogFile != "" {
		output = &logfile.Writer{Path: cfg.LogFile, MaxBytes: 50 << 20, Keep: 5}
	}
	log := slog.New(slog.NewJSONHandler(output, &slog.HandlerOptions{Level: logLevel()}))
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
	capabilities := detectCapabilities(ctx, cfg)
	detected := capabilities()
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
		VideoToolbox: detected.VideoToolbox,
		Log:          log,
	}
	executor.PruneSources(cfg.SourceCacheTTL)

	r := &runner.Runner{
		Client:       protocol.NewClient(cfg.EngineAPIURL, cfg.WorkerToken, version, nil),
		Executor:     executor,
		Capabilities: capabilities,
		Slots:        cfg.MaxConcurrentEncodes,
		Timeout:      stages.Timeout,
		AfterItem:    func() { executor.PruneSources(cfg.SourceCacheTTL) },
		Log:          log,
	}
	log.Info("worker starting", "version", version, "engine", cfg.EngineAPIURL, "protocol", protocol.Version,
		"slots", r.Slots, "videotoolbox", detected.VideoToolbox, "bucket", cfg.OutputBucket)
	if err := r.Run(ctx); err != nil {
		os.Exit(1)
	}
}

// detectCapabilities checks the hardware once and returns a function that adds
// the current free disk space.
func detectCapabilities(ctx context.Context, cfg config.Config) func() protocol.Capabilities {
	caps := protocol.Capabilities{
		Cores: runtime.NumCPU(), MaxConcurrentEncodes: cfg.MaxConcurrentEncodes,
		OS: runtime.GOOS, Arch: runtime.GOARCH, AgentVersion: version,
	}
	if runtime.GOOS == "darwin" {
		tools := media.Tools{FFmpeg: cfg.FFmpegPath, FFprobe: cfg.FFprobePath}
		caps.VideoToolbox = !cfg.VideoToolboxDisabled && tools.HasVideoToolbox(ctx)
		caps.HWEncode = caps.VideoToolbox
		_, err := exec.LookPath(cfg.WhisperPath)
		caps.MetalWhisper = err == nil && runtime.GOARCH == "arm64"
	}
	return func() protocol.Capabilities {
		now := caps
		now.FreeDiskBytes, _ = source.FreeBytes(cfg.ScratchDir)
		return now
	}
}

func logLevel() slog.Level {
	if os.Getenv("LOG_LEVEL") == "debug" {
		return slog.LevelDebug
	}
	return slog.LevelInfo
}
