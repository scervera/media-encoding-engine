// Package protocol is the worker's client for the engine's /internal/v1 worker
// protocol. Workers make outbound HTTPS calls only.
package protocol

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// Version is the worker protocol version this agent speaks. The server accepts
// its own version and the one before it.
const Version = 1

// VersionHeader carries the protocol version on every request and response.
const VersionHeader = "Engine-Protocol-Version"

// Capabilities a worker reports. Work items route on these.
type Capabilities struct {
	VideoToolbox         bool   `json:"videotoolbox,omitempty"`
	MetalWhisper         bool   `json:"metal_whisper,omitempty"`
	HWEncode             bool   `json:"hw_encode,omitempty"`
	Cores                int    `json:"cores,omitempty"`
	MemoryBytes          uint64 `json:"memory_bytes,omitempty"`
	FreeDiskBytes        uint64 `json:"free_disk_bytes,omitempty"`
	TotalDiskBytes       uint64 `json:"total_disk_bytes,omitempty"`
	MaxConcurrentEncodes int    `json:"max_concurrent_encodes,omitempty"`
	OS                   string `json:"os,omitempty"`
	Arch                 string `json:"arch,omitempty"`
	AgentVersion         string `json:"agent_version,omitempty"`
}

// PingResponse is the server's answer to an idle heartbeat.
type PingResponse struct {
	Worker     string `json:"worker"`
	ServerTime string `json:"server_time"`
}

// APIError is the engine's error shape: {"error": {"code", "message", "details"}}.
type APIError struct {
	Status  int
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *APIError) Error() string {
	return fmt.Sprintf("engine API %d %s: %s", e.Status, e.Code, e.Message)
}

// Retryable reports whether the request may succeed if sent again later.
func (e *APIError) Retryable() bool {
	return e.Status == http.StatusTooManyRequests || e.Status >= 500
}

// IsLeaseLost reports whether the engine says this worker no longer holds the
// item's lease (it expired and the item moved on). The worker must stop work on
// it and must not complete or fail it.
func IsLeaseLost(err error) bool {
	var apiErr *APIError
	return errors.As(err, &apiErr) && apiErr.Status == http.StatusConflict
}

// IsFatal reports whether the engine rejected the worker itself (bad token, or a
// protocol version it no longer accepts). Retrying cannot fix that.
func IsFatal(err error) bool {
	var apiErr *APIError
	if !errors.As(err, &apiErr) {
		return false
	}
	return apiErr.Status == http.StatusUnauthorized || apiErr.Status == http.StatusForbidden ||
		apiErr.Status == http.StatusUpgradeRequired
}

// MaxClaimWait is the longest the engine holds a claim request open.
const MaxClaimWait = 25 * time.Second

// WorkItem is a leased unit of work.
type WorkItem struct {
	ID                       int64           `json:"id"`
	Stage                    string          `json:"stage"`
	Rung                     string          `json:"rung"`
	Attempt                  int             `json:"attempt"`
	MaxAttempts              int             `json:"max_attempts"`
	LeaseToken               string          `json:"lease_token"`
	LeaseExpiresAt           time.Time       `json:"lease_expires_at"`
	HeartbeatIntervalSeconds int             `json:"heartbeat_interval_seconds"`
	Payload                  json.RawMessage `json:"payload"`
}

// HeartbeatInterval is how often to extend the lease.
func (w *WorkItem) HeartbeatInterval() time.Duration {
	if w.HeartbeatIntervalSeconds <= 0 {
		return 30 * time.Second
	}
	return time.Duration(w.HeartbeatIntervalSeconds) * time.Second
}

// Claim asks for the best eligible item of the given stages, waiting up to wait for
// one. It returns nil and no error when there is nothing to do.
func (c *Client) Claim(ctx context.Context, caps Capabilities, stages []string, wait time.Duration) (*WorkItem, error) {
	if wait > MaxClaimWait {
		wait = MaxClaimWait
	}
	var out struct {
		WorkItem *WorkItem `json:"work_item"`
	}
	body := map[string]any{"capabilities": caps, "stages": stages, "wait_seconds": wait.Seconds()}
	if _, err := c.post(ctx, "/internal/v1/work_items/claim", body, &out); err != nil {
		return nil, err
	}
	return out.WorkItem, nil
}

// Heartbeat extends the item's lease and reports progress (0-100).
func (c *Client) Heartbeat(ctx context.Context, item *WorkItem, progress float64) error {
	_, err := c.post(ctx, fmt.Sprintf("/internal/v1/work_items/%d/heartbeat", item.ID),
		map[string]any{"lease_token": item.LeaseToken, "progress": progress}, nil)
	return err
}

// Complete reports the item's result. Completing an item twice is harmless.
func (c *Client) Complete(ctx context.Context, item *WorkItem, result any) error {
	_, err := c.post(ctx, fmt.Sprintf("/internal/v1/work_items/%d/complete", item.ID),
		map[string]any{"lease_token": item.LeaseToken, "result": result}, nil)
	return err
}

// Fail reports a failed attempt. The engine retries retryable failures with
// backoff until the item's attempts run out.
func (c *Client) Fail(ctx context.Context, item *WorkItem, code, message string, retryable bool) error {
	if len(message) > 2000 {
		message = message[:2000]
	}
	_, err := c.post(ctx, fmt.Sprintf("/internal/v1/work_items/%d/fail", item.ID), map[string]any{
		"lease_token": item.LeaseToken, "error_code": code, "message": message, "retryable": retryable,
	}, nil)
	return err
}

// Client talks to the engine API with a worker token.
type Client struct {
	baseURL    string
	token      string
	userAgent  string
	httpClient *http.Client
}

// NewClient returns a client for the engine at baseURL.
func NewClient(baseURL, token, agentVersion string, httpClient *http.Client) *Client {
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 60 * time.Second}
	}
	return &Client{
		baseURL:    strings.TrimRight(baseURL, "/"),
		token:      token,
		userAgent:  "media-engine-worker/" + agentVersion,
		httpClient: httpClient,
	}
}

// Ping sends an idle heartbeat with the worker's current capabilities.
func (c *Client) Ping(ctx context.Context, caps Capabilities) (PingResponse, error) {
	var out PingResponse
	_, err := c.post(ctx, "/internal/v1/workers/ping", map[string]any{"capabilities": caps}, &out)
	return out, err
}

// post sends a JSON request and decodes a JSON answer into out. A 204 leaves out
// untouched.
func (c *Client) post(ctx context.Context, path string, body, out any) (int, error) {
	payload, err := json.Marshal(body)
	if err != nil {
		return 0, fmt.Errorf("encode request: %w", err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+path, bytes.NewReader(payload))
	if err != nil {
		return 0, fmt.Errorf("build request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", c.userAgent)
	req.Header.Set(VersionHeader, fmt.Sprint(Version))

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, fmt.Errorf("POST %s: %w", path, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return resp.StatusCode, fmt.Errorf("read response: %w", err)
	}

	if resp.StatusCode >= 300 {
		apiErr := &APIError{Status: resp.StatusCode, Code: "http_error", Message: http.StatusText(resp.StatusCode)}
		var envelope struct {
			Error *APIError `json:"error"`
		}
		if json.Unmarshal(data, &envelope) == nil && envelope.Error != nil {
			apiErr.Code, apiErr.Message = envelope.Error.Code, envelope.Error.Message
		}
		return resp.StatusCode, apiErr
	}
	if out == nil || resp.StatusCode == http.StatusNoContent || len(data) == 0 {
		return resp.StatusCode, nil
	}
	if err := json.Unmarshal(data, out); err != nil {
		return resp.StatusCode, fmt.Errorf("decode response: %w", err)
	}
	return resp.StatusCode, nil
}
