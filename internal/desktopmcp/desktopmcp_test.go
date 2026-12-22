package desktopmcp

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func connect(t *testing.T, d Deps) *mcp.ClientSession {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	st, ct := mcp.NewInMemoryTransports()
	go func() { _ = NewServer(d, "test").Run(ctx, st) }()
	cs, err := mcp.NewClient(&mcp.Implementation{Name: "test-client", Version: "0"}, nil).Connect(ctx, ct, nil)
	require.NoError(t, err)
	t.Cleanup(func() { cs.Close() })
	return cs
}

func TestTools(t *testing.T) {
	subject := NewServer

	t.Run("Lists all desktop tools", func(t *testing.T) {
		_ = subject
		cs := connect(t, Deps{})

		res, err := cs.ListTools(context.Background(), nil)

		require.NoError(t, err)
		var names []string
		for _, tl := range res.Tools {
			names = append(names, tl.Name)
		}
		assert.ElementsMatch(t, []string{
			"desktop_state",
			"desktop_snapshot",
			"desktop_screenshot",
			"desktop_act",
			"desktop_clipboard",
		}, names)
	})

	t.Run("desktop_state formats permissions, displays, and windows", func(t *testing.T) {
		cs := connect(t, Deps{
			State: func(ctx context.Context) (StateResponse, error) {
				return StateResponse{
					Paused:       false,
					Permissions:  Permissions{Accessibility: true, ScreenRecording: true},
					Cursor:       Point{X: 320, Y: 180},
					FrontmostApp: &AppInfo{Name: "Notes", BundleID: "com.apple.Notes", PID: 42},
					Displays:     []Display{{ID: 1, X: 0, Y: 0, Width: 1440, Height: 900, Scale: 2, Main: true}},
					Windows:      []WindowInfo{{ID: 9, App: "Notes", PID: 42, Title: "Scratch", Frame: Rect{X: 10, Y: 30, Width: 800, Height: 600}, Frontmost: true}},
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{Name: "desktop_state", Arguments: map[string]any{}})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		require.Len(t, res.Content, 1)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Contains(t, txt, "accessibility=true screen_recording=true")
		assert.Contains(t, txt, "frontmost: Notes (com.apple.Notes) pid=42")
		assert.Contains(t, txt, `id=9 app="Notes" pid=42 title="Scratch"`)
	})

	t.Run("desktop_snapshot forwards filters and returns compact tree text", func(t *testing.T) {
		cs := connect(t, Deps{
			Snapshot: func(ctx context.Context, req SnapshotRequest) (SnapshotResponse, error) {
				assert.Equal(t, SnapshotRequest{App: "Notes", Query: "New", MaxDepth: 6, MaxElements: 50}, req)
				return SnapshotResponse{
					SnapshotID:  "s7",
					App:         "Notes",
					BundleID:    "com.apple.Notes",
					PID:         42,
					WindowTitle: "Scratch",
					WindowFrame: &Rect{X: 0, Y: 25, Width: 800, Height: 600},
					Tree:        `@e1 [AXButton] "New Note" (120,44 28x24)`,
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_snapshot",
			Arguments: map[string]any{"app": "Notes", "query": "New", "max_depth": 6, "max_elements": 50},
		})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		require.Len(t, res.Content, 1)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Contains(t, txt, "snapshot_id: s7")
		assert.Contains(t, txt, `@e1 [AXButton] "New Note"`)
	})

	t.Run("desktop_screenshot returns metadata text and decoded ImageContent", func(t *testing.T) {
		fakeJPEG := []byte{0xff, 0xd8, 0xff, 0xd9}
		cs := connect(t, Deps{
			Screenshot: func(ctx context.Context, req ScreenshotRequest) (ScreenshotResponse, error) {
				assert.Equal(t, "window", req.Scope)
				assert.Equal(t, 1280, req.MaxWidth)
				return ScreenshotResponse{
					MIMEType:     "image/jpeg",
					DataBase64:   base64.StdEncoding.EncodeToString(fakeJPEG),
					ImageWidth:   1280,
					ImageHeight:  800,
					CaptureFrame: Rect{X: 10, Y: 25, Width: 1280, Height: 800},
					CoordScaleX:  1.0,
					CoordScaleY:  1.0,
					App:          "Notes",
					WindowTitle:  "Scratch",
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_screenshot",
			Arguments: map[string]any{"scope": "window", "max_width": 1280},
		})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		require.Len(t, res.Content, 2)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Contains(t, txt, "1280x800 image/jpeg")
		assert.Contains(t, txt, "1:1 logical points")
		img := res.Content[1].(*mcp.ImageContent)
		assert.Equal(t, "image/jpeg", img.MIMEType)
		assert.Equal(t, fakeJPEG, img.Data)
	})

	t.Run("desktop_act executes batched steps and returns trailing snapshot and screenshot", func(t *testing.T) {
		fakeJPEG := []byte{0xff, 0xd8, 0x01, 0xd9}
		cs := connect(t, Deps{
			Act: func(ctx context.Context, req ActRequest) (ActResponse, error) {
				require.Len(t, req.Steps, 2)
				assert.Equal(t, "click", req.Steps[0].Action)
				assert.Equal(t, "@e1", req.Steps[0].Ref)
				assert.Equal(t, "type", req.Steps[1].Action)
				assert.Equal(t, "hello", req.Steps[1].Text)
				assert.True(t, req.ReturnSnapshot)
				assert.True(t, req.ReturnScreenshot)
				return ActResponse{
					CompletedSteps: 2,
					Results: []StepResult{
						{Step: 0, Action: "click", Detail: "clicked @e1"},
						{Step: 1, Action: "type", Detail: "typed 5 chars"},
					},
					Snapshot: &SnapshotResponse{
						SnapshotID: "s8",
						App:        "Notes",
						PID:        42,
						Tree:       `@e1 [AXTextArea] val="hello"`,
					},
					Screenshot: &ScreenshotResponse{
						MIMEType:     "image/jpeg",
						DataBase64:   base64.StdEncoding.EncodeToString(fakeJPEG),
						ImageWidth:   640,
						ImageHeight:  480,
						CaptureFrame: Rect{X: 0, Y: 25, Width: 1280, Height: 960},
						CoordScaleX:  2.0,
						CoordScaleY:  2.0,
					},
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name: "desktop_act",
			Arguments: map[string]any{
				"steps": []map[string]any{
					{"action": "click", "ref": "@e1"},
					{"action": "type", "text": "hello"},
				},
				"return_snapshot":   true,
				"return_screenshot": true,
			},
		})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		require.Len(t, res.Content, 3)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Contains(t, txt, "Completed 2 step(s):")
		assert.Contains(t, txt, "snapshot_id: s8")
		shotMeta := res.Content[1].(*mcp.TextContent).Text
		assert.Contains(t, shotMeta, "scale=(2.0000, 2.0000)")
		img := res.Content[2].(*mcp.ImageContent)
		assert.Equal(t, fakeJPEG, img.Data)
	})

	t.Run("desktop_act rejects empty step list", func(t *testing.T) {
		cs := connect(t, Deps{
			Act: func(ctx context.Context, req ActRequest) (ActResponse, error) {
				t.Fatal("should not call backend with empty steps")
				return ActResponse{}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_act",
			Arguments: map[string]any{"steps": []map[string]any{}},
		})

		require.NoError(t, err)
		assert.True(t, res.IsError)
	})

	t.Run("desktop_act preserves completed steps when trailing captures fail", func(t *testing.T) {
		cs := connect(t, Deps{
			Act: func(ctx context.Context, req ActRequest) (ActResponse, error) {
				return ActResponse{
					CompletedSteps:  1,
					Results:         []StepResult{{Step: 0, Action: "click", Detail: "clicked @e1"}},
					SnapshotError:   "sensitive app focused",
					ScreenshotError: "screen recording permission missing",
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name: "desktop_act",
			Arguments: map[string]any{
				"steps":             []map[string]any{{"action": "click", "ref": "@e1"}},
				"return_snapshot":   true,
				"return_screenshot": true,
			},
		})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		require.Len(t, res.Content, 1)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Contains(t, txt, "Completed 1 step(s):")
		assert.Contains(t, txt, "trailing snapshot error: sensitive app focused")
		assert.Contains(t, txt, "trailing screenshot error: screen recording permission missing")
	})

	t.Run("desktop_clipboard rejects invalid action", func(t *testing.T) {
		cs := connect(t, Deps{
			Clipboard: func(ctx context.Context, req ClipboardRequest) (ClipboardResponse, error) {
				t.Fatal("should not call backend for invalid clipboard action")
				return ClipboardResponse{}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_clipboard",
			Arguments: map[string]any{"action": "clear"},
		})

		require.NoError(t, err)
		assert.True(t, res.IsError)
	})

	t.Run("desktop_clipboard gets and sets pasteboard text", func(t *testing.T) {
		var saved string
		cs := connect(t, Deps{
			Clipboard: func(ctx context.Context, req ClipboardRequest) (ClipboardResponse, error) {
				if req.Action == "set" {
					saved = req.Text
					return ClipboardResponse{Text: saved}, nil
				}
				return ClipboardResponse{Text: saved}, nil
			},
		})

		setRes, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_clipboard",
			Arguments: map[string]any{"action": "set", "text": "copied snippet"},
		})
		require.NoError(t, err)
		assert.False(t, setRes.IsError)

		getRes, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_clipboard",
			Arguments: map[string]any{"action": "get"},
		})
		require.NoError(t, err)
		assert.False(t, getRes.IsError)
		assert.Equal(t, "copied snippet", getRes.Content[0].(*mcp.TextContent).Text)
	})
}

func TestClient(t *testing.T) {
	subject := NewClient

	t.Run("Rejects missing or invalid URL", func(t *testing.T) {
		_, err := subject(ClientConfig{})
		assert.Error(t, err)

		_, err = subject(ClientConfig{BaseURL: "ftp://127.0.0.1:9444"})
		assert.Error(t, err)
	})

	t.Run("Sends bearer token and decodes JSON response", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			assert.Equal(t, http.MethodGet, r.Method)
			assert.Equal(t, "/v1/state", r.URL.Path)
			assert.Equal(t, "Bearer secret-token", r.Header.Get("Authorization"))
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(StateResponse{
				Permissions: Permissions{Accessibility: true},
			})
		}))
		t.Cleanup(srv.Close)

		c, err := subject(ClientConfig{BaseURL: srv.URL, Token: "secret-token"})
		require.NoError(t, err)

		st, err := c.State(context.Background())

		require.NoError(t, err)
		assert.True(t, st.Permissions.Accessibility)
	})

	t.Run("Surfaces structured helper error messages", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusForbidden)
			_, _ = w.Write([]byte(`{"error":"desktop control is paused"}`))
		}))
		t.Cleanup(srv.Close)

		c, err := subject(ClientConfig{BaseURL: srv.URL})
		require.NoError(t, err)

		_, err = c.Snapshot(context.Background(), SnapshotRequest{})

		require.Error(t, err)
		assert.Contains(t, err.Error(), "desktop control is paused")
	})

	t.Run("Reports unreachable helper clearly", func(t *testing.T) {
		srv := httptest.NewServer(http.NotFoundHandler())
		url := srv.URL
		srv.Close()

		c, err := subject(ClientConfig{BaseURL: url, Timeout: 2 * time.Second})
		require.NoError(t, err)

		_, err = c.State(context.Background())

		require.Error(t, err)
		assert.Contains(t, err.Error(), "offline or unreachable")
	})
}
