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
			"desktop_task",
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
				assert.Fail(t, "should not call backend with empty steps")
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
				assert.Fail(t, "should not call backend for invalid clipboard action")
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

	t.Run("desktop_task runs local autonomous loop and formats step timings", func(t *testing.T) {
		cs := connect(t, Deps{
			Task: func(ctx context.Context, req TaskRequest) (TaskResponse, error) {
				assert.Equal(t, "Create a new note", req.Goal)
				assert.Equal(t, "Notes", req.App)
				assert.Equal(t, 8, req.MaxSteps)
				assert.True(t, req.UseVision)
				return TaskResponse{
					Done:       true,
					Summary:    "Created a new note in Notes",
					Iterations: 2,
					TotalMS:    610,
					Model:      "gemini-2.5-flash-lite",
					Steps: []TaskStepLog{
						{Iteration: 1, CaptureMS: 18, LLMMS: 240, ActMS: 15, UsedVision: true, Actions: []string{"key: pressed cmd+n"}},
						{Iteration: 2, CaptureMS: 14, LLMMS: 210, ActMS: 0, UsedVision: true, Note: "New note visible"},
					},
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name: "desktop_task",
			Arguments: map[string]any{
				"goal":       "Create a new note",
				"app":        "Notes",
				"max_steps":  8,
				"use_vision": true,
			},
		})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		require.Len(t, res.Content, 1)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Contains(t, txt, "status: done (2 iteration(s), 610ms total, model=gemini-2.5-flash-lite)")
		assert.Contains(t, txt, "summary: Created a new note in Notes")
		assert.Contains(t, txt, "[1] cap=18ms llm=240ms act=15ms vision: key: pressed cmd+n")
		assert.Contains(t, txt, "[2] cap=14ms llm=210ms act=0ms vision (New note visible)")
	})

	t.Run("desktop_task rejects empty goal, out-of-range max_steps, and nil handler", func(t *testing.T) {
		cs := connect(t, Deps{
			Task: func(ctx context.Context, req TaskRequest) (TaskResponse, error) {
				assert.Fail(t, "should not call backend with invalid input")
				return TaskResponse{}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_task",
			Arguments: map[string]any{"goal": "   "},
		})
		require.NoError(t, err)
		assert.True(t, res.IsError)

		resNeg, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_task",
			Arguments: map[string]any{"goal": "Click OK", "max_steps": -1},
		})
		require.NoError(t, err)
		assert.True(t, resNeg.IsError)

		resHigh, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_task",
			Arguments: map[string]any{"goal": "Click OK", "max_steps": 26},
		})
		require.NoError(t, err)
		assert.True(t, resHigh.IsError)

		unconfigured := connect(t, Deps{})
		resNil, err := unconfigured.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_task",
			Arguments: map[string]any{"goal": "Click OK"},
		})
		require.NoError(t, err)
		assert.True(t, resNil.IsError)
		assert.Contains(t, resNil.Content[0].(*mcp.TextContent).Text, "not configured")
	})

	t.Run("desktop_task formats incomplete run with empty model and no steps", func(t *testing.T) {
		cs := connect(t, Deps{
			Task: func(ctx context.Context, req TaskRequest) (TaskResponse, error) {
				assert.Equal(t, "Notes", req.App)
				return TaskResponse{
					Done:       false,
					Summary:    "timed out before finishing",
					Iterations: 0,
					TotalMS:    90000,
				}, nil
			},
		})

		res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
			Name:      "desktop_task",
			Arguments: map[string]any{"goal": "Wait", "app": "  Notes  "},
		})

		require.NoError(t, err)
		assert.False(t, res.IsError)
		txt := res.Content[0].(*mcp.TextContent).Text
		assert.Equal(t, "status: incomplete (0 iteration(s), 90000ms total)\nsummary: timed out before finishing", txt)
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

	t.Run("Task posts to /v1/task with computed timeout_ms and honors minTaskTimeout floor", func(t *testing.T) {
		origFloor := minTaskTimeout
		minTaskTimeout = 400 * time.Millisecond
		t.Cleanup(func() { minTaskTimeout = origFloor })

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			assert.Equal(t, http.MethodPost, r.Method)
			assert.Equal(t, "/v1/task", r.URL.Path)
			var in TaskRequest
			require.NoError(t, json.NewDecoder(r.Body).Decode(&in))
			assert.Equal(t, "Focus search bar", in.Goal)
			assert.Equal(t, "Notes", in.App)
			assert.GreaterOrEqual(t, in.TimeoutMS, 5000)
			// Sleep past ClientConfig.Timeout (60ms) but under minTaskTimeout (400ms).
			time.Sleep(120 * time.Millisecond)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(TaskResponse{
				Done:       true,
				Summary:    "Focused search bar",
				Iterations: 1,
				TotalMS:    290,
				Model:      "gemini-2.5-flash-lite",
			})
		}))
		t.Cleanup(srv.Close)

		c, err := subject(ClientConfig{BaseURL: srv.URL, Token: "tok", Timeout: 60 * time.Millisecond})
		require.NoError(t, err)

		res, err := c.Task(context.Background(), TaskRequest{Goal: "Focus search bar", App: "Notes"})

		require.NoError(t, err)
		assert.True(t, res.Done)
		assert.Equal(t, 290, res.TotalMS)
		assert.Equal(t, "gemini-2.5-flash-lite", res.Model)
	})

	t.Run("Reports per-request timeout separately from offline and caller cancellation", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			select {
			case <-time.After(500 * time.Millisecond):
			case <-r.Context().Done():
			}
		}))
		t.Cleanup(srv.Close)

		c, err := subject(ClientConfig{BaseURL: srv.URL, Timeout: 60 * time.Millisecond})
		require.NoError(t, err)

		_, err = c.State(context.Background())
		require.Error(t, err)
		assert.Contains(t, err.Error(), "timed out after")
		assert.NotContains(t, err.Error(), "offline or unreachable")

		callerCtx, cancel := context.WithCancel(context.Background())
		cancel()
		_, err = c.State(callerCtx)
		assert.ErrorIs(t, err, context.Canceled)
	})
}
