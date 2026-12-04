package protocol

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestPingSendsTokenVersionAndCapabilities(t *testing.T) {
	var got struct {
		Capabilities Capabilities `json:"capabilities"`
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/internal/v1/workers/ping" || r.Method != http.MethodPost {
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
		if r.Header.Get("Authorization") != "Bearer mew_abc_secret" {
			t.Errorf("missing bearer token")
		}
		if r.Header.Get(VersionHeader) != "1" {
			t.Errorf("missing protocol version header")
		}
		_ = json.NewDecoder(r.Body).Decode(&got)
		_, _ = w.Write([]byte(`{"worker":"wkr_1","server_time":"2026-12-04T00:00:00Z"}`))
	}))
	defer srv.Close()

	c := NewClient(srv.URL+"/", "mew_abc_secret", "test", srv.Client())
	resp, err := c.Ping(context.Background(), Capabilities{Cores: 16, VideoToolbox: true})
	if err != nil {
		t.Fatalf("ping: %v", err)
	}
	if resp.Worker != "wkr_1" || got.Capabilities.Cores != 16 || !got.Capabilities.VideoToolbox {
		t.Fatalf("unexpected exchange: resp=%+v sent=%+v", resp, got.Capabilities)
	}
}

func TestErrorsUseTheEngineErrorShape(t *testing.T) {
	cases := []struct {
		status    int
		body      string
		code      string
		retryable bool
	}{
		{401, `{"error":{"code":"unauthorized","message":"Missing or invalid credentials"}}`, "unauthorized", false},
		{426, `{"error":{"code":"unsupported_protocol_version","message":"no"}}`, "unsupported_protocol_version", false},
		{503, `not json`, "http_error", true},
		{429, `{"error":{"code":"rate_limited","message":"slow down"}}`, "rate_limited", true},
	}
	for _, tc := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(tc.status)
			_, _ = w.Write([]byte(tc.body))
		}))
		_, err := NewClient(srv.URL, "t", "test", srv.Client()).Ping(context.Background(), Capabilities{})
		srv.Close()

		var apiErr *APIError
		if !errors.As(err, &apiErr) {
			t.Fatalf("status %d: expected APIError, got %v", tc.status, err)
		}
		if apiErr.Code != tc.code || apiErr.Retryable() != tc.retryable {
			t.Errorf("status %d: got code=%s retryable=%v", tc.status, apiErr.Code, apiErr.Retryable())
		}
	}
}
