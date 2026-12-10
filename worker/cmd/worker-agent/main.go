// Command worker-agent is the engine's pull-based worker. It claims work items
// from the engine API over HTTPS and runs ffmpeg and Whisper
// locally. It has no database access and accepts no inbound connections.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"os"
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
	"github.com/scervera/media-encoding-engine/worker/internal/transcribe"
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
	if err := prepareScratch(cfg.ScratchDir); err != nil {
		log.Error("scratch directory is missing or not writable", "dir", cfg.ScratchDir, "error", err)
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
	// Left behind if the agent was killed. Nothing is running yet.
	_ = os.RemoveAll(filepath.Join(cfg.ScratchDir, "work"))
	lanes := []runner.Lane{
		{Slots: cfg.MaxConcurrentEncodes, Stages: []string{"fetch", "encode", "assets", "audio"}},
		{Slots: 1, Stages: []string{"frame"}}, // a viewer is waiting
	}
	if cfg.WhisperModel != "" {
		engine, err := transcription(cfg, log)
		if err != nil {
			log.Error("transcription is configured but cannot run", "error", err)
			os.Exit(2)
		}
		executor.Transcription = engine
		// Its own slot: a transcript should not wait for the encodes.
		lanes = append(lanes, runner.Lane{Slots: 1, Stages: []string{"transcribe"}})
	}

	r := &runner.Runner{
		Client:       protocol.NewClient(cfg.EngineAPIURL, cfg.WorkerToken, version, nil),
		Executor:     executor,
		Capabilities: capabilities,
		Lanes:        lanes,
		Timeout:      stages.Timeout,
		AfterItem:    func() { executor.PruneSources(cfg.SourceCacheTTL) },
		Log:          log,
	}
	log.Info("worker starting", "version", version, "engine", cfg.EngineAPIURL, "protocol", protocol.Version,
		"slots", cfg.MaxConcurrentEncodes, "videotoolbox", detected.VideoToolbox,
		"transcribes", executor.Transcription != nil, "bucket", cfg.OutputBucket)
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
		caps.MetalWhisper = cfg.WhisperModel != "" && whisper(cfg).Check() == nil && runtime.GOARCH == "arm64"
	}
	return func() protocol.Capabilities {
		now := caps
		now.FreeDiskBytes, now.TotalDiskBytes, _ = source.DiskBytes(cfg.ScratchDir)
		return now
	}
}

func whisper(cfg config.Config) transcribe.WhisperCpp {
	return transcribe.WhisperCpp{Path: cfg.WhisperPath, Model: cfg.WhisperModel, Threads: min(runtime.NumCPU(), 8)}
}

func transcription(cfg config.Config, log *slog.Logger) (*transcribe.Engine, error) {
	local := whisper(cfg)
	if err := local.Check(); err != nil {
		return nil, err
	}
	detector := transcribe.Detector{Path: cfg.WhisperVADPath, Model: cfg.WhisperVADModel}
	if err := detector.Check(); err != nil {
		return nil, err
	}
	engine := &transcribe.Engine{Detector: detector, Transcriber: local}
	if cfg.HostedWhisperURL != "" {
		engine.Transcriber = transcribe.Fallback{
			Primary:    local,
			Secondary:  transcribe.Hosted{URL: cfg.HostedWhisperURL, APIKey: cfg.HostedWhisperAPIKey, Model: cfg.HostedWhisperModel},
			OnFallback: func(err error) { log.Warn("using hosted transcription", "reason", err) },
		}
	}
	return engine, nil
}

// prepareScratch checks that the scratch directory exists and makes its
// subdirectories. It never creates the directory itself: on a Mac it may be on
// an external volume, and when that volume is not mounted its path under
// /Volumes is missing; creating it would fill the startup disk instead. launchd
// starts the agent again until the volume is back. The check runs here, not in
// run-worker.sh, because macOS grants access to external volumes per program:
// this one has Full Disk Access, the shell does not.
func prepareScratch(dir string) error {
	info, err := os.Stat(dir)
	if err != nil {
		if errors.Is(err, fs.ErrPermission) {
			return fmt.Errorf("%w (on a Mac, give worker-agent Full Disk Access)", err)
		}
		return fmt.Errorf("%w (is its volume mounted?)", err)
	}
	if !info.IsDir() {
		return fmt.Errorf("%s is not a directory", dir)
	}
	for _, sub := range []string{"sources", "tmp"} {
		if err := os.MkdirAll(filepath.Join(dir, sub), 0o700); err != nil {
			if errors.Is(err, fs.ErrPermission) {
				return fmt.Errorf("%w (on a Mac, give worker-agent Full Disk Access)", err)
			}
			return err
		}
	}
	return nil
}

func logLevel() slog.Level {
	if os.Getenv("LOG_LEVEL") == "debug" {
		return slog.LevelDebug
	}
	return slog.LevelInfo
}
