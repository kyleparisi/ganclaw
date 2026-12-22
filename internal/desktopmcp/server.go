package desktopmcp

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"math"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// Deps are the desktop helper calls exposed by the MCP server; *Client provides them.
type Deps struct {
	State      func(context.Context) (StateResponse, error)
	Snapshot   func(context.Context, SnapshotRequest) (SnapshotResponse, error)
	Screenshot func(context.Context, ScreenshotRequest) (ScreenshotResponse, error)
	Act        func(context.Context, ActRequest) (ActResponse, error)
	Clipboard  func(context.Context, ClipboardRequest) (ClipboardResponse, error)
	Task       func(context.Context, TaskRequest) (TaskResponse, error)
}

type stateIn struct{}

type snapshotIn struct {
	App         string `json:"app,omitempty" jsonschema:"Optional application name or bundle ID (defaults to frontmost app)"`
	PID         int32  `json:"pid,omitempty" jsonschema:"Optional target process ID"`
	WindowID    uint32 `json:"window_id,omitempty" jsonschema:"Optional window ID from desktop_state"`
	Query       string `json:"query,omitempty" jsonschema:"Optional case-insensitive substring filter on role, title, label, or value"`
	MaxDepth    int    `json:"max_depth,omitempty" jsonschema:"Maximum accessibility tree depth (default 8, max 16)"`
	MaxElements int    `json:"max_elements,omitempty" jsonschema:"Maximum elements to include (default 200, max 500)"`
}

type screenshotIn struct {
	Scope     string  `json:"scope,omitempty" jsonschema:"Capture scope: window (default, active/matching window), display, or region"`
	App       string  `json:"app,omitempty" jsonschema:"Optional app name or bundle ID when scope is window"`
	WindowID  uint32  `json:"window_id,omitempty" jsonschema:"Optional window ID from desktop_state when scope is window"`
	DisplayID uint32  `json:"display_id,omitempty" jsonschema:"Optional display ID from desktop_state when scope is display"`
	Region    *Rect   `json:"region,omitempty" jsonschema:"Logical screen rectangle {x, y, width, height} required when scope is region"`
	MaxWidth  int     `json:"max_width,omitempty" jsonschema:"Maximum output image width in pixels (default 1440 for 1:1 logical coordinates on laptops)"`
	Quality   float64 `json:"quality,omitempty" jsonschema:"JPEG quality from 0.1 to 1.0 (default 0.72)"`
}

type actIn struct {
	SnapshotID         string       `json:"snapshot_id,omitempty" jsonschema:"Snapshot ID that @ref targets come from (defaults to the most recent snapshot)"`
	Steps              []ActionStep `json:"steps" jsonschema:"Ordered list of actions to run in a single round-trip"`
	ReturnSnapshot     bool         `json:"return_snapshot,omitempty" jsonschema:"Capture and return a fresh accessibility snapshot after all steps complete"`
	ReturnScreenshot   bool         `json:"return_screenshot,omitempty" jsonschema:"Capture and return an active-window screenshot after all steps complete"`
	SnapshotApp        string       `json:"snapshot_app,omitempty" jsonschema:"Optional app name or bundle ID for the trailing snapshot"`
	ScreenshotMaxWidth int          `json:"screenshot_max_width,omitempty" jsonschema:"Optional max width in pixels for the trailing screenshot"`
}

type clipboardIn struct {
	Action string `json:"action" jsonschema:"get or set"`
	Text   string `json:"text,omitempty" jsonschema:"Text to place on the clipboard when action is set"`
}

type taskIn struct {
	Goal      string `json:"goal" jsonschema:"Plain-English GUI goal to accomplish on the Mac (e.g. 'Open Notes and create a new note titled Grocery List')"`
	App       string `json:"app,omitempty" jsonschema:"Optional application name or bundle ID to activate and target first"`
	MaxSteps  int    `json:"max_steps,omitempty" jsonschema:"Maximum observe-decide-act iterations (default 12, max 25)"`
	UseVision bool   `json:"use_vision,omitempty" jsonschema:"Attach a fast screenshot on every step instead of only when the Accessibility tree is sparse"`
}

// NewServer returns an MCP server exposing native macOS desktop controls.
func NewServer(d Deps, version string) *mcp.Server {
	s := mcp.NewServer(&mcp.Implementation{Name: "ganclaw-desktop", Version: version}, nil)

	mcp.AddTool(s, &mcp.Tool{
		Name:        "desktop_state",
		Description: "Inspect the Mac's current state without taking a screenshot: running frontmost app, visible windows and their logical frames, attached displays, cursor position, and permission/pause status. Use this first to orient quickly.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, _ stateIn) (*mcp.CallToolResult, any, error) {
		if d.State == nil {
			return nil, nil, errors.New("desktop_state is not configured")
		}
		st, err := d.State(ctx)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{
			Content: []mcp.Content{&mcp.TextContent{Text: formatState(st)}},
		}, nil, nil
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "desktop_snapshot",
		Description: "Capture a compact Accessibility (AX) tree snapshot of the frontmost or specified macOS app window with clickable @e1, @e2... refs and logical screen coordinates. Much faster and more accurate than screenshots for native macOS apps.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in snapshotIn) (*mcp.CallToolResult, any, error) {
		if d.Snapshot == nil {
			return nil, nil, errors.New("desktop_snapshot is not configured")
		}
		snap, err := d.Snapshot(ctx, SnapshotRequest{
			App:         in.App,
			PID:         in.PID,
			WindowID:    in.WindowID,
			Query:       in.Query,
			MaxDepth:    in.MaxDepth,
			MaxElements: in.MaxElements,
		})
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{
			Content: []mcp.Content{&mcp.TextContent{Text: formatSnapshot(snap)}},
		}, nil, nil
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "desktop_screenshot",
		Description: "Capture a fast JPEG screenshot of the active window, a specific window, a display, or a region via ScreenCaptureKit. Use when visual inspection is needed or when an app does not expose accessibility elements.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in screenshotIn) (*mcp.CallToolResult, any, error) {
		if d.Screenshot == nil {
			return nil, nil, errors.New("desktop_screenshot is not configured")
		}
		shot, err := d.Screenshot(ctx, ScreenshotRequest{
			Scope:     in.Scope,
			App:       in.App,
			WindowID:  in.WindowID,
			DisplayID: in.DisplayID,
			Region:    in.Region,
			MaxWidth:  in.MaxWidth,
			Quality:   in.Quality,
		})
		if err != nil {
			return nil, nil, err
		}
		content, err := formatScreenshotContent(shot)
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{Content: content}, nil, nil
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "desktop_act",
		Description: "Execute one or more desktop actions in a single round-trip (activate, click, double_click, right_click, move, drag, type, set_value, key, scroll, wait). Batch steps together for speed and optionally request a trailing snapshot or screenshot.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in actIn) (*mcp.CallToolResult, any, error) {
		if d.Act == nil {
			return nil, nil, errors.New("desktop_act is not configured")
		}
		if len(in.Steps) == 0 {
			return nil, nil, errors.New("steps must contain at least one action")
		}
		res, err := d.Act(ctx, ActRequest{
			SnapshotID:         in.SnapshotID,
			Steps:              in.Steps,
			ReturnSnapshot:     in.ReturnSnapshot,
			ReturnScreenshot:   in.ReturnScreenshot,
			SnapshotApp:        in.SnapshotApp,
			ScreenshotMaxWidth: in.ScreenshotMaxWidth,
		})
		if err != nil {
			return nil, nil, err
		}
		var b strings.Builder
		fmt.Fprintf(&b, "Completed %d step(s):", res.CompletedSteps)
		for _, r := range res.Results {
			fmt.Fprintf(&b, "\n- [%d] %s: %s", r.Step, r.Action, r.Detail)
		}
		if res.Snapshot != nil {
			b.WriteString("\n\n")
			b.WriteString(formatSnapshot(*res.Snapshot))
		} else if res.SnapshotError != "" {
			fmt.Fprintf(&b, "\n\ntrailing snapshot error: %s", res.SnapshotError)
		}
		if res.ScreenshotError != "" {
			fmt.Fprintf(&b, "\n\ntrailing screenshot error: %s", res.ScreenshotError)
		}
		content := []mcp.Content{&mcp.TextContent{Text: b.String()}}
		if res.Screenshot != nil {
			shotContent, err := formatScreenshotContent(*res.Screenshot)
			if err != nil {
				return nil, nil, err
			}
			content = append(content, shotContent...)
		}
		return &mcp.CallToolResult{Content: content}, nil, nil
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "desktop_clipboard",
		Description: "Read or write the Mac's plain-text clipboard (useful for pasting long text with cmd+v instead of typing character-by-character).",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in clipboardIn) (*mcp.CallToolResult, any, error) {
		if d.Clipboard == nil {
			return nil, nil, errors.New("desktop_clipboard is not configured")
		}
		action := strings.ToLower(strings.TrimSpace(in.Action))
		if action != "get" && action != "set" {
			return nil, nil, fmt.Errorf("invalid clipboard action %q: want get or set", in.Action)
		}
		res, err := d.Clipboard(ctx, ClipboardRequest{Action: action, Text: in.Text})
		if err != nil {
			return nil, nil, err
		}
		if action == "set" {
			return &mcp.CallToolResult{
				Content: []mcp.Content{&mcp.TextContent{Text: fmt.Sprintf("Clipboard updated (%d bytes).", len(in.Text))}},
			}, nil, nil
		}
		return &mcp.CallToolResult{
			Content: []mcp.Content{&mcp.TextContent{Text: res.Text}},
		}, nil, nil
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "desktop_task",
		Description: "Run a fast, autonomous multi-step GUI task directly on the Mac using a low-latency local observe-decide-act loop (zero server round-trip per click). Prefer this over calling desktop_snapshot/desktop_act repeatedly for multi-step UI interactions.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in taskIn) (*mcp.CallToolResult, any, error) {
		if d.Task == nil {
			return nil, nil, errors.New("desktop_task is not configured")
		}
		goal := strings.TrimSpace(in.Goal)
		if goal == "" {
			return nil, nil, errors.New("goal must not be empty")
		}
		if in.MaxSteps < 0 || in.MaxSteps > 25 {
			return nil, nil, errors.New("max_steps must be between 1 and 25")
		}
		res, err := d.Task(ctx, TaskRequest{
			Goal:      goal,
			App:       strings.TrimSpace(in.App),
			MaxSteps:  in.MaxSteps,
			UseVision: in.UseVision,
		})
		if err != nil {
			return nil, nil, err
		}
		return &mcp.CallToolResult{
			Content: []mcp.Content{&mcp.TextContent{Text: formatTask(res)}},
		}, nil, nil
	})

	return s
}

func formatState(st StateResponse) string {
	var b strings.Builder
	fmt.Fprintf(&b, "status: paused=%t accessibility=%t screen_recording=%t\n",
		st.Paused, st.Permissions.Accessibility, st.Permissions.ScreenRecording)
	fmt.Fprintf(&b, "cursor: (%.0f, %.0f)\n", st.Cursor.X, st.Cursor.Y)
	if st.FrontmostApp != nil {
		fmt.Fprintf(&b, "frontmost: %s", st.FrontmostApp.Name)
		if st.FrontmostApp.BundleID != "" {
			fmt.Fprintf(&b, " (%s)", st.FrontmostApp.BundleID)
		}
		fmt.Fprintf(&b, " pid=%d\n", st.FrontmostApp.PID)
	}
	if len(st.Displays) > 0 {
		b.WriteString("displays:\n")
		for _, d := range st.Displays {
			mainTag := ""
			if d.Main {
				mainTag = " main"
			}
			fmt.Fprintf(&b, "- id=%d frame=(%.0f,%.0f %.0fx%.0f) scale=%.1fx%s\n",
				d.ID, d.X, d.Y, d.Width, d.Height, d.Scale, mainTag)
		}
	}
	if len(st.Windows) > 0 {
		b.WriteString("windows:\n")
		for _, w := range st.Windows {
			front := ""
			if w.Frontmost {
				front = " *"
			}
			title := w.Title
			if title == "" {
				title = "(untitled)"
			}
			fmt.Fprintf(&b, "- id=%d app=%q pid=%d title=%q frame=(%.0f,%.0f %.0fx%.0f)%s\n",
				w.ID, w.App, w.PID, title, w.Frame.X, w.Frame.Y, w.Frame.Width, w.Frame.Height, front)
		}
	}
	return strings.TrimRight(b.String(), "\n")
}

func formatSnapshot(s SnapshotResponse) string {
	var b strings.Builder
	fmt.Fprintf(&b, "snapshot_id: %s\n", s.SnapshotID)
	fmt.Fprintf(&b, "app: %s", s.App)
	if s.BundleID != "" {
		fmt.Fprintf(&b, " (%s)", s.BundleID)
	}
	fmt.Fprintf(&b, " pid=%d", s.PID)
	if s.WindowTitle != "" {
		fmt.Fprintf(&b, " window=%q", s.WindowTitle)
	}
	if s.WindowFrame != nil {
		fmt.Fprintf(&b, " frame=(%.0f,%.0f %.0fx%.0f)",
			s.WindowFrame.X, s.WindowFrame.Y, s.WindowFrame.Width, s.WindowFrame.Height)
	}
	if s.Truncated {
		fmt.Fprintf(&b, " [truncated; visited=%d]", s.TotalVisited)
	}
	if strings.TrimSpace(s.Tree) != "" {
		b.WriteString("\n")
		b.WriteString(strings.TrimRight(s.Tree, "\n"))
	} else {
		b.WriteString("\n(no matching accessibility elements)")
	}
	return b.String()
}

func formatScreenshotContent(shot ScreenshotResponse) ([]mcp.Content, error) {
	raw, err := base64.StdEncoding.DecodeString(shot.DataBase64)
	if err != nil {
		return nil, fmt.Errorf("decode screenshot image: %w", err)
	}
	mime := strings.TrimSpace(shot.MIMEType)
	if mime == "" {
		mime = "image/jpeg"
	}
	scaleX := shot.CoordScaleX
	if scaleX <= 0 {
		scaleX = 1
	}
	scaleY := shot.CoordScaleY
	if scaleY <= 0 {
		scaleY = 1
	}

	var meta strings.Builder
	fmt.Fprintf(&meta, "screenshot: %dx%d %s", shot.ImageWidth, shot.ImageHeight, mime)
	if shot.App != "" {
		fmt.Fprintf(&meta, " app=%q", shot.App)
	}
	if shot.WindowTitle != "" {
		fmt.Fprintf(&meta, " window=%q", shot.WindowTitle)
	}
	fmt.Fprintf(&meta, "\ncapture_frame: (%.0f, %.0f, %.0fx%.0f)",
		shot.CaptureFrame.X, shot.CaptureFrame.Y, shot.CaptureFrame.Width, shot.CaptureFrame.Height)
	if math.Abs(scaleX-1.0) < 0.005 && math.Abs(scaleY-1.0) < 0.005 {
		fmt.Fprintf(&meta, "\ncoordinates: 1:1 logical points — screen_x = %.0f + image_x, screen_y = %.0f + image_y",
			shot.CaptureFrame.X, shot.CaptureFrame.Y)
	} else {
		fmt.Fprintf(&meta, "\ncoordinates: scale=(%.4f, %.4f) — screen_x = %.0f + image_x*%.4f, screen_y = %.0f + image_y*%.4f",
			scaleX, scaleY, shot.CaptureFrame.X, scaleX, shot.CaptureFrame.Y, scaleY)
	}

	return []mcp.Content{
		&mcp.TextContent{Text: meta.String()},
		&mcp.ImageContent{Data: raw, MIMEType: mime},
	}, nil
}

func formatTask(r TaskResponse) string {
	var b strings.Builder
	status := "incomplete"
	if r.Done {
		status = "done"
	}
	fmt.Fprintf(&b, "status: %s (%d iteration(s), %dms total", status, r.Iterations, r.TotalMS)
	if r.Model != "" {
		fmt.Fprintf(&b, ", model=%s", r.Model)
	}
	b.WriteString(")\n")
	if strings.TrimSpace(r.Summary) != "" {
		fmt.Fprintf(&b, "summary: %s\n", strings.TrimSpace(r.Summary))
	}
	if len(r.Steps) > 0 {
		b.WriteString("steps:\n")
		for _, st := range r.Steps {
			vis := ""
			if st.UsedVision {
				vis = " vision"
			}
			fmt.Fprintf(&b, "- [%d] cap=%dms llm=%dms act=%dms%s", st.Iteration, st.CaptureMS, st.LLMMS, st.ActMS, vis)
			if len(st.Actions) > 0 {
				fmt.Fprintf(&b, ": %s", strings.Join(st.Actions, "; "))
			}
			if strings.TrimSpace(st.Note) != "" {
				fmt.Fprintf(&b, " (%s)", strings.TrimSpace(st.Note))
			}
			b.WriteByte('\n')
		}
	}
	return strings.TrimRight(b.String(), "\n")
}
