package protocol

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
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

func TestClaimReturnsItemOrNil(t *testing.T) {
	empty := false
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["wait_seconds"].(float64) != 25 {
			t.Errorf("wait_seconds should be capped at 25, got %v", body["wait_seconds"])
		}
		if empty {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		_, _ = w.Write([]byte(`{"work_item":{"id":7,"stage":"encode","rung":"360p","attempt":1,"lease_token":"lt",
			"lease_expires_at":"2026-12-04T00:02:00Z","heartbeat_interval_seconds":30,"payload":{"run_id":"run_1"}}}`))
	}))
	defer srv.Close()
	c := NewClient(srv.URL, "t", "test", srv.Client())

	item, err := c.Claim(context.Background(), Capabilities{}, []string{"encode"}, time.Minute)
	if err != nil || item == nil || item.ID != 7 || item.Rung != "360p" || item.LeaseToken != "lt" ||
		item.HeartbeatInterval() != 30*time.Second || string(item.Payload) != `{"run_id":"run_1"}` {
		t.Fatalf("unexpected claim: %+v, %v", item, err)
	}
	empty = true
	item, err = c.Claim(context.Background(), Capabilities{}, []string{"encode"}, time.Minute)
	if err != nil || item != nil {
		t.Fatalf("204 should mean no item: %+v, %v", item, err)
	}
}

func TestLeaseCallsSendTheLeaseToken(t *testing.T) {
	var paths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["lease_token"] != "lt" {
			t.Errorf("%s: missing lease token", r.URL.Path)
		}
		paths = append(paths, r.URL.Path)
		if r.URL.Path == "/internal/v1/work_items/7/heartbeat" {
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error":{"code":"lease_lost","message":"gone"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"status":"completed"}`))
	}))
	defer srv.Close()
	c := NewClient(srv.URL, "t", "test", srv.Client())
	item := &WorkItem{ID: 7, LeaseToken: "lt"}

	if err := c.Heartbeat(context.Background(), item, 50); !IsLeaseLost(err) {
		t.Fatalf("409 should be a lost lease, got %v", err)
	}
	if err := c.Complete(context.Background(), item, map[string]any{"ok": true}); err != nil {
		t.Fatal(err)
	}
	if err := c.Fail(context.Background(), item, "encode_failed", "boom", true); err != nil {
		t.Fatal(err)
	}
	if len(paths) != 3 || paths[2] != "/internal/v1/work_items/7/fail" {
		t.Fatalf("unexpected calls: %v", paths)
	}
}

func TestIsFatal(t *testing.T) {
	for status, want := range map[int]bool{401: true, 403: true, 426: true, 409: false, 500: false} {
		if got := IsFatal(&APIError{Status: status}); got != want {
			t.Errorf("IsFatal(%d) = %v", status, got)
		}
	}
	if IsFatal(errors.New("network")) {
		t.Error("a network error is not fatal")
	}
}
