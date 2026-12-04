// Package protocol is the worker's client for the engine's /internal/v1 worker
// protocol. Workers make outbound HTTPS calls only.
package protocol

import (
	"bytes"
	"context"
	"encoding/json"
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
	err := c.post(ctx, "/internal/v1/workers/ping", map[string]any{"capabilities": caps}, &out)
	return out, err
}

func (c *Client) post(ctx context.Context, path string, body, out any) error {
	payload, err := json.Marshal(body)
	if err != nil {
		return fmt.Errorf("encode request: %w", err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+path, bytes.NewReader(payload))
	if err != nil {
		return fmt.Errorf("build request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", c.userAgent)
	req.Header.Set(VersionHeader, fmt.Sprint(Version))

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("POST %s: %w", path, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return fmt.Errorf("read response: %w", err)
	}

	if resp.StatusCode >= 300 {
		apiErr := &APIError{Status: resp.StatusCode, Code: "http_error", Message: http.StatusText(resp.StatusCode)}
		var envelope struct {
			Error *APIError `json:"error"`
		}
		if json.Unmarshal(data, &envelope) == nil && envelope.Error != nil {
			apiErr.Code, apiErr.Message = envelope.Error.Code, envelope.Error.Message
		}
		return apiErr
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(data, out); err != nil {
		return fmt.Errorf("decode response: %w", err)
	}
	return nil
}
