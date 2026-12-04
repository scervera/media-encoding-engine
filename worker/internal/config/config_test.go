package config

import (
	"strings"
	"testing"
	"time"
)

func env(values map[string]string) func(string) string {
	return func(key string) string { return values[key] }
}

func valid() map[string]string {
	return map[string]string{
		"ENGINE_API_URL": "https://engine.example", "WORKER_TOKEN": "mew_a_b", "OUTPUT_BUCKET": "out",
		"S3_ENDPOINT": "https://acct.r2.cloudflarestorage.com", "R2_ACCESS_KEY_ID": "k", "R2_SECRET_ACCESS_KEY": "s",
	}
}

func TestFromEnvDefaults(t *testing.T) {
	cfg, err := FromEnv(env(valid()))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.MaxConcurrentEncodes != 1 || cfg.S3Region != "auto" || cfg.FFmpegPath != "ffmpeg" ||
		cfg.SourceCacheTTL != 6*time.Hour || cfg.MaxSourceBytes != 20<<30 || cfg.AllowInsecureSourceURLs {
		t.Fatalf("unexpected defaults: %+v", cfg)
	}
}

func TestFromEnvParsesOverrides(t *testing.T) {
	values := valid()
	values["ALLOW_INSECURE_SOURCE_URLS"] = "true"
	values["S3_FORCE_PATH_STYLE"] = "true"
	values["LOUDNORM_I"] = "-14"
	values["MAX_CONCURRENT_ENCODES"] = "3"
	cfg, err := FromEnv(env(values))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !cfg.AllowInsecureSourceURLs || !cfg.S3ForcePathStyle || cfg.LoudnormI != -14 || cfg.MaxConcurrentEncodes != 3 {
		t.Fatalf("overrides not applied: %+v", cfg)
	}
}

func TestFromEnvReportsEveryProblem(t *testing.T) {
	_, err := FromEnv(env(map[string]string{"ENGINE_API_URL": "ftp://x", "MAX_CONCURRENT_ENCODES": "0", "ALLOW_INSECURE_SOURCE_URLS": "maybe"}))
	if err == nil {
		t.Fatal("expected an error")
	}
	for _, want := range []string{"ENGINE_API_URL must be", "WORKER_TOKEN is required", "OUTPUT_BUCKET is required",
		"R2_SECRET_ACCESS_KEY is required", "MAX_CONCURRENT_ENCODES", "ALLOW_INSECURE_SOURCE_URLS"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error %q does not mention %q", err, want)
		}
	}
}
