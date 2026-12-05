// Package config reads the worker agent's settings from the environment.
// Workers hold no database credentials: only the engine API URL, a worker token
// and bucket-scoped R2 credentials (build spec: "Security").
package config

import (
	"errors"
	"fmt"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// Config holds the agent's runtime settings.
type Config struct {
	EngineAPIURL string
	WorkerToken  string
	ScratchDir   string
	// MaxConcurrentEncodes is set from the M2 benchmark, not by guess.
	MaxConcurrentEncodes int

	FFmpegPath  string
	FFprobePath string
	// WhisperPath and WhisperVADPath are whisper.cpp's whisper-cli and
	// whisper-vad-speech-segments. The worker transcribes only when WhisperModel is set.
	WhisperPath     string
	WhisperVADPath  string
	WhisperModel    string
	WhisperVADModel string
	// HostedWhisperURL, when set, is an OpenAI-compatible API that takes over when a
	// local transcription fails or is too slow. It receives the audio.
	HostedWhisperURL    string
	HostedWhisperAPIKey string
	HostedWhisperModel  string

	// LogFile, when set, gets the log instead of stdout, rotated by size.
	LogFile string
	// VideoToolboxDisabled keeps a Mac on software encoding.
	VideoToolboxDisabled bool

	S3Endpoint        string
	S3Region          string
	S3ForcePathStyle  bool
	OutputBucket      string
	R2AccessKeyID     string
	R2SecretAccessKey string

	// AllowInsecureSourceURLs permits http and private source addresses.
	// Dev and CI only (Garage on the Compose network).
	AllowInsecureSourceURLs bool
	// MaxSourceBytes caps a download when the engine's payload sets no limit.
	MaxSourceBytes int64
	// SourceCacheTTL is how long a downloaded source stays for the run's
	// later encode items.
	SourceCacheTTL time.Duration

	LoudnormDisabled bool
	LoudnormI        float64
	LoudnormTP       float64
	LoudnormLRA      float64
}

// FromEnv builds a Config from environment variables, applying defaults. It
// reports every problem at once.
func FromEnv(getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	cfg := Config{
		EngineAPIURL:         getenv("ENGINE_API_URL"),
		WorkerToken:          getenv("WORKER_TOKEN"),
		ScratchDir:           valueOr(getenv("SCRATCH_DIR"), os.TempDir()),
		MaxConcurrentEncodes: 1,
		FFmpegPath:           valueOr(getenv("FFMPEG_PATH"), "ffmpeg"),
		FFprobePath:          valueOr(getenv("FFPROBE_PATH"), "ffprobe"),
		WhisperPath:          valueOr(getenv("WHISPER_CPP_PATH"), "whisper-cli"),
		WhisperVADPath:       valueOr(getenv("WHISPER_VAD_PATH"), "whisper-vad-speech-segments"),
		WhisperModel:         getenv("WHISPER_MODEL"),
		WhisperVADModel:      getenv("WHISPER_VAD_MODEL"),
		HostedWhisperURL:     getenv("HOSTED_WHISPER_URL"),
		HostedWhisperAPIKey:  getenv("HOSTED_WHISPER_API_KEY"),
		HostedWhisperModel:   valueOr(getenv("HOSTED_WHISPER_MODEL"), "whisper-1"),
		LogFile:              getenv("LOG_FILE"),
		S3Endpoint:           getenv("S3_ENDPOINT"),
		S3Region:             valueOr(getenv("S3_REGION"), "auto"),
		OutputBucket:         getenv("OUTPUT_BUCKET"),
		R2AccessKeyID:        getenv("R2_ACCESS_KEY_ID"),
		R2SecretAccessKey:    getenv("R2_SECRET_ACCESS_KEY"),
		MaxSourceBytes:       20 << 30,
		SourceCacheTTL:       6 * time.Hour,
	}
	var errs []error
	if cfg.EngineAPIURL == "" {
		errs = append(errs, errors.New("ENGINE_API_URL is required"))
	} else if u, err := url.Parse(cfg.EngineAPIURL); err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") {
		errs = append(errs, fmt.Errorf("ENGINE_API_URL must be an http(s) URL, got %q", cfg.EngineAPIURL))
	}
	for name, value := range map[string]string{
		"WORKER_TOKEN": cfg.WorkerToken, "OUTPUT_BUCKET": cfg.OutputBucket, "S3_ENDPOINT": cfg.S3Endpoint,
		"R2_ACCESS_KEY_ID": cfg.R2AccessKeyID, "R2_SECRET_ACCESS_KEY": cfg.R2SecretAccessKey,
	} {
		if value == "" {
			errs = append(errs, fmt.Errorf("%s is required", name))
		}
	}

	if (cfg.WhisperModel == "") != (cfg.WhisperVADModel == "") {
		errs = append(errs, errors.New("WHISPER_MODEL and WHISPER_VAD_MODEL must be set together"))
	}
	if cfg.HostedWhisperURL != "" && (!strings.HasPrefix(cfg.HostedWhisperURL, "https://") || cfg.HostedWhisperAPIKey == "" || cfg.WhisperModel == "") {
		errs = append(errs, errors.New("HOSTED_WHISPER_URL must be an https URL and needs HOSTED_WHISPER_API_KEY and WHISPER_MODEL"))
	}

	parseBool := func(name string, into *bool) {
		if v := getenv(name); v != "" {
			b, err := strconv.ParseBool(v)
			if err != nil {
				errs = append(errs, fmt.Errorf("%s must be true or false, got %q", name, v))
				return
			}
			*into = b
		}
	}
	parseBool("S3_FORCE_PATH_STYLE", &cfg.S3ForcePathStyle)
	parseBool("ALLOW_INSECURE_SOURCE_URLS", &cfg.AllowInsecureSourceURLs)
	parseBool("LOUDNORM_DISABLED", &cfg.LoudnormDisabled)
	parseBool("VIDEOTOOLBOX_DISABLED", &cfg.VideoToolboxDisabled)

	if v := getenv("MAX_CONCURRENT_ENCODES"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			errs = append(errs, fmt.Errorf("MAX_CONCURRENT_ENCODES must be a positive integer, got %q", v))
		} else {
			cfg.MaxConcurrentEncodes = n
		}
	}
	if v := getenv("MAX_SOURCE_BYTES"); v != "" {
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n < 1 {
			errs = append(errs, fmt.Errorf("MAX_SOURCE_BYTES must be a positive integer, got %q", v))
		} else {
			cfg.MaxSourceBytes = n
		}
	}
	if v := getenv("SOURCE_CACHE_TTL"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d < time.Minute {
			errs = append(errs, fmt.Errorf("SOURCE_CACHE_TTL must be a duration of at least 1m, got %q", v))
		} else {
			cfg.SourceCacheTTL = d
		}
	}
	for name, into := range map[string]*float64{"LOUDNORM_I": &cfg.LoudnormI, "LOUDNORM_TP": &cfg.LoudnormTP, "LOUDNORM_LRA": &cfg.LoudnormLRA} {
		if v := getenv(name); v != "" {
			f, err := strconv.ParseFloat(v, 64)
			if err != nil {
				errs = append(errs, fmt.Errorf("%s must be a number, got %q", name, v))
			} else {
				*into = f
			}
		}
	}
	return cfg, errors.Join(errs...)
}

func valueOr(v, fallback string) string {
	if v == "" {
		return fallback
	}
	return v
}
