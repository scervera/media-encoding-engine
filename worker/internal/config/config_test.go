package config

import (
	"strings"
	"testing"
	"time"
)

func env(values map[string]string) func(string) string {
	return func(key string) string { return values[key] }
}

func TestFromEnvDefaults(t *testing.T) {
	cfg, err := FromEnv(env(map[string]string{"ENGINE_API_URL": "https://engine.example", "WORKER_TOKEN": "mew_a_b"}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.PingInterval != 30*time.Second || cfg.MaxConcurrentEncodes != 1 {
		t.Fatalf("unexpected defaults: %+v", cfg)
	}
}

func TestFromEnvReportsEveryProblem(t *testing.T) {
	_, err := FromEnv(env(map[string]string{"ENGINE_API_URL": "ftp://x", "PING_INTERVAL": "5ms", "MAX_CONCURRENT_ENCODES": "0"}))
	if err == nil {
		t.Fatal("expected an error")
	}
	for _, want := range []string{"ENGINE_API_URL must be", "WORKER_TOKEN is required", "PING_INTERVAL", "MAX_CONCURRENT_ENCODES"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error %q does not mention %q", err, want)
		}
	}
}
