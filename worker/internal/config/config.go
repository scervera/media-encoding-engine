// Package config reads the worker agent's settings from the environment.
// Workers hold no database credentials: only the engine API URL, a worker token
// and (from M1) bucket-scoped R2 credentials.
package config

import (
	"errors"
	"fmt"
	"net/url"
	"os"
	"strconv"
	"time"
)

// Config holds the agent's runtime settings.
type Config struct {
	EngineAPIURL string
	WorkerToken  string
	ScratchDir   string
	PingInterval time.Duration
	// MaxConcurrentEncodes is set from the M2 benchmark, not by guess.
	MaxConcurrentEncodes int
}

// FromEnv builds a Config from environment variables, applying defaults.
func FromEnv(getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	cfg := Config{
		EngineAPIURL:         getenv("ENGINE_API_URL"),
		WorkerToken:          getenv("WORKER_TOKEN"),
		ScratchDir:           valueOr(getenv("SCRATCH_DIR"), os.TempDir()),
		PingInterval:         30 * time.Second,
		MaxConcurrentEncodes: 1,
	}

	var errs []error
	if cfg.EngineAPIURL == "" {
		errs = append(errs, errors.New("ENGINE_API_URL is required"))
	} else if u, err := url.Parse(cfg.EngineAPIURL); err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") {
		errs = append(errs, fmt.Errorf("ENGINE_API_URL must be an http(s) URL, got %q", cfg.EngineAPIURL))
	}
	if cfg.WorkerToken == "" {
		errs = append(errs, errors.New("WORKER_TOKEN is required"))
	}
	if v := getenv("PING_INTERVAL"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d < time.Second {
			errs = append(errs, fmt.Errorf("PING_INTERVAL must be a duration of at least 1s, got %q", v))
		} else {
			cfg.PingInterval = d
		}
	}
	if v := getenv("MAX_CONCURRENT_ENCODES"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			errs = append(errs, fmt.Errorf("MAX_CONCURRENT_ENCODES must be a positive integer, got %q", v))
		} else {
			cfg.MaxConcurrentEncodes = n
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
