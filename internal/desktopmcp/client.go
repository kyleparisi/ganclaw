// Package desktopmcp implements a stdio MCP server that bridges agent tool
// calls to a native macOS desktop automation helper over loopback HTTP.
package desktopmcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Rect is a rectangle in macOS global logical screen coordinates (points).
type Rect struct {
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

// Point is a position in macOS global logical screen coordinates (points).
type Point struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
}

// Permissions reports the helper's current macOS TCC permission grants.
type Permissions struct {
	Accessibility   bool `json:"accessibility"`
	ScreenRecording bool `json:"screen_recording"`
}

// Display describes one attached display in logical screen coordinates.
type Display struct {
	ID     uint32  `json:"id"`
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
	Scale  float64 `json:"scale"`
	Main   bool    `json:"main"`
}

// AppInfo identifies a running macOS application.
type AppInfo struct {
	Name     string `json:"name"`
	BundleID string `json:"bundle_id,omitempty"`
	PID      int32  `json:"pid"`
}

// WindowInfo describes an on-screen macOS window.
type WindowInfo struct {
	ID        uint32 `json:"id"`
	App       string `json:"app"`
	BundleID  string `json:"bundle_id,omitempty"`
	PID       int32  `json:"pid"`
	Title     string `json:"title,omitempty"`
	Frame     Rect   `json:"frame"`
	Frontmost bool   `json:"frontmost,omitempty"`
}

// StateResponse is returned by GET /v1/state.
type StateResponse struct {
	Paused       bool         `json:"paused"`
	Permissions  Permissions  `json:"permissions"`
	Displays     []Display    `json:"displays"`
	Cursor       Point        `json:"cursor"`
	FrontmostApp *AppInfo     `json:"frontmost_app,omitempty"`
	Windows      []WindowInfo `json:"windows"`
}

// SnapshotRequest selects a window/app for an accessibility tree snapshot.
type SnapshotRequest struct {
	App         string `json:"app,omitempty"`
	PID         int32  `json:"pid,omitempty"`
	WindowID    uint32 `json:"window_id,omitempty"`
	Query       string `json:"query,omitempty"`
	MaxDepth    int    `json:"max_depth,omitempty"`
	MaxElements int    `json:"max_elements,omitempty"`
}

// SnapshotElement is one interactive or text element from the AX tree.
type SnapshotElement struct {
	Ref         string   `json:"ref"`
	Role        string   `json:"role"`
	Subrole     string   `json:"subrole,omitempty"`
	Title       string   `json:"title,omitempty"`
	Description string   `json:"description,omitempty"`
	Value       string   `json:"value,omitempty"`
	Enabled     bool     `json:"enabled"`
	Focused     bool     `json:"focused,omitempty"`
	Frame       *Rect    `json:"frame,omitempty"`
	Actions     []string `json:"actions,omitempty"`
}

// SnapshotResponse is returned by POST /v1/snapshot.
type SnapshotResponse struct {
	SnapshotID   string            `json:"snapshot_id"`
	App          string            `json:"app"`
	BundleID     string            `json:"bundle_id,omitempty"`
	PID          int32             `json:"pid"`
	WindowTitle  string            `json:"window_title,omitempty"`
	WindowFrame  *Rect             `json:"window_frame,omitempty"`
	Truncated    bool              `json:"truncated,omitempty"`
	TotalVisited int               `json:"total_visited,omitempty"`
	Tree         string            `json:"tree"`
	Elements     []SnapshotElement `json:"elements,omitempty"`
}

// ScreenshotRequest captures a window, display, or screen region.
type ScreenshotRequest struct {
	Scope     string  `json:"scope,omitempty"`
	App       string  `json:"app,omitempty"`
	WindowID  uint32  `json:"window_id,omitempty"`
	DisplayID uint32  `json:"display_id,omitempty"`
	Region    *Rect   `json:"region,omitempty"`
	MaxWidth  int     `json:"max_width,omitempty"`
	Quality   float64 `json:"quality,omitempty"`
}

// ScreenshotResponse is returned by POST /v1/screenshot.
type ScreenshotResponse struct {
	MIMEType     string  `json:"mime_type"`
	DataBase64   string  `json:"data_base64"`
	ImageWidth   int     `json:"image_width"`
	ImageHeight  int     `json:"image_height"`
	CaptureFrame Rect    `json:"capture_frame"`
	CoordScaleX  float64 `json:"coord_scale_x"`
	CoordScaleY  float64 `json:"coord_scale_y"`
	App          string  `json:"app,omitempty"`
	WindowTitle  string  `json:"window_title,omitempty"`
}

// ActionStep is one step inside a batched desktop_act request.
type ActionStep struct {
	Action     string   `json:"action" jsonschema:"Action to perform: activate, click, double_click, right_click, move, drag, type, set_value, key, scroll, wait"`
	App        string   `json:"app,omitempty" jsonschema:"App name or bundle ID for activate"`
	Ref        string   `json:"ref,omitempty" jsonschema:"Element ref from desktop_snapshot (e.g. @e3) for click, double_click, right_click, move, scroll, or set_value"`
	X          *float64 `json:"x,omitempty" jsonschema:"Global screen logical X coordinate (points)"`
	Y          *float64 `json:"y,omitempty" jsonschema:"Global screen logical Y coordinate (points)"`
	ToX        *float64 `json:"to_x,omitempty" jsonschema:"Destination global screen logical X coordinate for drag"`
	ToY        *float64 `json:"to_y,omitempty" jsonschema:"Destination global screen logical Y coordinate for drag"`
	Button     string   `json:"button,omitempty" jsonschema:"Mouse button for click: left (default), right, center"`
	Count      *int     `json:"count,omitempty" jsonschema:"Click count override (1-3, e.g. 2 for double-click)"`
	Text       string   `json:"text,omitempty" jsonschema:"Text for type (max 4000 chars) or set_value"`
	Key        string   `json:"key,omitempty" jsonschema:"Key name for key action (e.g. return, tab, escape, space, delete, up, down, left, right, f1..f12, or a single character like c, v, l)"`
	Modifiers  []string `json:"modifiers,omitempty" jsonschema:"Optional modifier keys: cmd, shift, opt, ctrl, fn"`
	DX         *float64 `json:"dx,omitempty" jsonschema:"Horizontal scroll delta in pixels for scroll"`
	DY         *float64 `json:"dy,omitempty" jsonschema:"Vertical scroll delta in pixels for scroll (negative scrolls down)"`
	MS         *int     `json:"ms,omitempty" jsonschema:"Milliseconds to wait for wait action (0-5000)"`
	DurationMS *int     `json:"duration_ms,omitempty" jsonschema:"Duration in milliseconds for drag (20-3000, default 180)"`
}

// ActRequest executes a sequence of desktop actions in one round-trip.
type ActRequest struct {
	SnapshotID         string       `json:"snapshot_id,omitempty"`
	Steps              []ActionStep `json:"steps"`
	ReturnSnapshot     bool         `json:"return_snapshot,omitempty"`
	ReturnScreenshot   bool         `json:"return_screenshot,omitempty"`
	SnapshotApp        string       `json:"snapshot_app,omitempty"`
	ScreenshotMaxWidth int          `json:"screenshot_max_width,omitempty"`
}

// StepResult reports the outcome of one executed step.
type StepResult struct {
	Step   int    `json:"step"`
	Action string `json:"action"`
	Detail string `json:"detail"`
}

// ActResponse is returned by POST /v1/act.
type ActResponse struct {
	CompletedSteps  int                 `json:"completed_steps"`
	Results         []StepResult        `json:"results"`
	Snapshot        *SnapshotResponse   `json:"snapshot,omitempty"`
	Screenshot      *ScreenshotResponse `json:"screenshot,omitempty"`
	SnapshotError   string              `json:"snapshot_error,omitempty"`
	ScreenshotError string              `json:"screenshot_error,omitempty"`
}

// ClipboardRequest reads or writes the macOS pasteboard.
type ClipboardRequest struct {
	Action string `json:"action"`
	Text   string `json:"text,omitempty"`
}

// ClipboardResponse is returned by POST /v1/clipboard.
type ClipboardResponse struct {
	Text string `json:"text"`
}

// TaskRequest runs an autonomous local observe-decide-act loop on the Mac.
type TaskRequest struct {
	Goal      string `json:"goal"`
	App       string `json:"app,omitempty"`
	MaxSteps  int    `json:"max_steps,omitempty"`
	UseVision bool   `json:"use_vision,omitempty"`
	TimeoutMS int    `json:"timeout_ms,omitempty"`
}

// TaskStepLog records per-iteration latency and actions for a desktop_task run.
type TaskStepLog struct {
	Iteration  int      `json:"iteration"`
	CaptureMS  int      `json:"capture_ms"`
	LLMMS      int      `json:"llm_ms"`
	ActMS      int      `json:"act_ms"`
	UsedVision bool     `json:"used_vision"`
	Actions    []string `json:"actions"`
	Note       string   `json:"note,omitempty"`
}

// TaskResponse is returned by POST /v1/task.
type TaskResponse struct {
	Done       bool          `json:"done"`
	Summary    string        `json:"summary"`
	Iterations int           `json:"iterations"`
	TotalMS    int           `json:"total_ms"`
	Model      string        `json:"model"`
	Steps      []TaskStepLog `json:"steps"`
}

// ClientConfig configures an HTTP Client for the macOS desktop helper.
type ClientConfig struct {
	BaseURL string
	Token   string
	Timeout time.Duration
	// HTTPClient overrides the default keep-alive client (mainly for tests).
	HTTPClient *http.Client
}

// Client talks to the macOS desktop helper over persistent loopback HTTP.
type Client struct {
	baseURL string
	token   string
	timeout time.Duration
	http    *http.Client
}

// NewClient validates cfg and returns a keep-alive HTTP client.
func NewClient(cfg ClientConfig) (*Client, error) {
	raw := strings.TrimSpace(cfg.BaseURL)
	if raw == "" {
		return nil, errors.New("desktop helper URL is required")
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, fmt.Errorf("invalid desktop helper URL %q: want http:// or https:// URL", raw)
	}
	timeout := cfg.Timeout
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	hc := cfg.HTTPClient
	if hc == nil {
		// Per-request timeouts are applied via context in doJSONWithTimeout so
		// multi-step /v1/task calls can exceed the default 30s single-call timeout.
		hc = &http.Client{
			Transport: &http.Transport{
				DialContext: (&net.Dialer{
					Timeout:   2 * time.Second,
					KeepAlive: 30 * time.Second,
				}).DialContext,
				MaxIdleConns:        8,
				MaxIdleConnsPerHost: 4,
				IdleConnTimeout:     90 * time.Second,
			},
		}
	}
	return &Client{
		baseURL: strings.TrimRight(raw, "/"),
		token:   cfg.Token,
		timeout: timeout,
		http:    hc,
	}, nil
}

func (c *Client) State(ctx context.Context) (StateResponse, error) {
	var out StateResponse
	err := c.doJSON(ctx, http.MethodGet, "/v1/state", nil, &out)
	return out, err
}

func (c *Client) Snapshot(ctx context.Context, req SnapshotRequest) (SnapshotResponse, error) {
	var out SnapshotResponse
	err := c.doJSON(ctx, http.MethodPost, "/v1/snapshot", req, &out)
	return out, err
}

func (c *Client) Screenshot(ctx context.Context, req ScreenshotRequest) (ScreenshotResponse, error) {
	var out ScreenshotResponse
	err := c.doJSON(ctx, http.MethodPost, "/v1/screenshot", req, &out)
	return out, err
}

func (c *Client) Act(ctx context.Context, req ActRequest) (ActResponse, error) {
	var out ActResponse
	err := c.doJSON(ctx, http.MethodPost, "/v1/act", req, &out)
	return out, err
}

func (c *Client) Clipboard(ctx context.Context, req ClipboardRequest) (ClipboardResponse, error) {
	var out ClipboardResponse
	err := c.doJSON(ctx, http.MethodPost, "/v1/clipboard", req, &out)
	return out, err
}

var minTaskTimeout = 120 * time.Second

func (c *Client) Task(ctx context.Context, req TaskRequest) (TaskResponse, error) {
	var out TaskResponse
	timeout := c.timeout
	if timeout < minTaskTimeout {
		timeout = minTaskTimeout
	}
	// Give the Mac runner a deadline slightly shorter than the HTTP timeout so it
	// stops cleanly and returns its step log instead of continuing after disconnect.
	if req.TimeoutMS <= 0 {
		margin := 10 * time.Second
		if timeout <= 2*margin {
			margin = timeout / 4
		}
		budgetMS := int((timeout - margin).Milliseconds())
		if budgetMS < 5000 {
			budgetMS = 5000
		}
		if budgetMS > 150000 {
			budgetMS = 150000
		}
		req.TimeoutMS = budgetMS
	}
	err := c.doJSONWithTimeout(ctx, timeout, http.MethodPost, "/v1/task", req, &out)
	return out, err
}

const maxResponseBytes = 20 << 20 // 20 MiB cap for screenshots

func (c *Client) doJSON(ctx context.Context, method, path string, in any, out any) error {
	return c.doJSONWithTimeout(ctx, c.timeout, method, path, in, out)
}

func (c *Client) doJSONWithTimeout(ctx context.Context, timeout time.Duration, method, path string, in any, out any) error {
	reqCtx := ctx
	var cancel context.CancelFunc
	if timeout > 0 {
		reqCtx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return fmt.Errorf("encode request: %w", err)
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(reqCtx, method, c.baseURL+path, body)
	if err != nil {
		return fmt.Errorf("build request: %w", err)
	}
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}

	resp, err := c.http.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if reqCtx.Err() != nil {
			return fmt.Errorf("desktop helper request timed out after %s: %w", timeout, reqCtx.Err())
		}
		return fmt.Errorf("desktop helper at %s is offline or unreachable: %w", c.baseURL, err)
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	if err != nil {
		return fmt.Errorf("read response from desktop helper: %w", err)
	}
	if len(raw) > maxResponseBytes {
		return fmt.Errorf("desktop helper response exceeded %d bytes", maxResponseBytes)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errBody struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(raw, &errBody) == nil && strings.TrimSpace(errBody.Error) != "" {
			return fmt.Errorf("desktop helper (%d): %s", resp.StatusCode, errBody.Error)
		}
		msg := strings.TrimSpace(string(raw))
		if msg == "" {
			msg = resp.Status
		}
		return fmt.Errorf("desktop helper (%d): %s", resp.StatusCode, msg)
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return fmt.Errorf("decode desktop helper response: %w", err)
	}
	return nil
}
