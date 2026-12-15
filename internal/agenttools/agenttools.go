// Package agenttools is an MCP server that gives agents ganclaw's own
// abilities: messaging people and asking or handing work to other agents.
// It runs as `ganclaw mcp`, a child of codex/claude, and talks to the
// gateway over its API socket.
package agenttools

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/kyleparisi/ganclaw/internal/api"
	"github.com/kyleparisi/ganclaw/internal/followup"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// Deps are the gateway calls the tools make; *api.Client provides them.
type Deps struct {
	OpenItems        func(context.Context, bool) ([]store.OpenItem, error)
	OpenItem         func(context.Context, string) (store.OpenItem, error)
	SaveOpenItem     func(context.Context, store.OpenItem) (store.OpenItem, error)
	ScheduleFollowup func(context.Context, api.FollowupRequest) (store.Followup, error)
	Followups        func(context.Context, string, bool) ([]store.Followup, error)
	CancelFollowup   func(context.Context, string) (store.Followup, error)
	TeamStatus       func(ctx context.Context, parent, agent string, includeIgnored bool, limit int) (api.TeamStatusResponse, error)
	SendToReport     func(ctx context.Context, agent string, req api.SendReportRequest) (api.SendReportResponse, error)
	MarkReportRead   func(ctx context.Context, agent string, throughMessageID int64) (store.AppReadState, error)
	SetReportIgnored func(ctx context.Context, agent string, ignored bool) (api.ReportIgnoredResponse, error)
	Tasks            func(context.Context, string, string) (api.TasksResponse, error)
	Messages         func(context.Context, string, int) (api.MessagesResponse, error)
	Send             func(ctx context.Context, req api.SendRequest) (api.SendResponse, error)
	Run              func(ctx context.Context, req api.RunRequest) (api.RunResponse, error)
	Agents           func(ctx context.Context) (api.AgentsResponse, error)
}

type SendIn struct {
	To   string `json:"to" jsonschema:"who to message: a contact name such as alex, or telegram:<bot>:<chat>"`
	Text string `json:"text" jsonschema:"the message"`
	Via  string `json:"via,omitempty" jsonschema:"bot to send through; defaults to the contact's default bot"`
}

type SendOut struct {
	Target string `json:"target"`
}

type AskIn struct {
	Agent   string `json:"agent" jsonschema:"agent to ask; see list_agents"`
	Prompt  string `json:"prompt" jsonschema:"the question or task, with all the context the other agent needs"`
	Session string `json:"session,omitempty" jsonschema:"name to continue an earlier conversation with that agent; empty starts a fresh one"`
	Fast    bool   `json:"fast,omitempty" jsonschema:"use the agent's faster, lower-cost model when configured; set true for quick lookups or simple questions, omit for coding, deep research, or complex reasoning. If fast switches providers, it has separate conversation history, so keep fast consistent when continuing a named session or use a fresh session"`
}

type AskOut struct {
	Agent    string `json:"agent"`
	Provider string `json:"provider"`
	Answer   string `json:"answer"`
}

type CrossReviewIn struct {
	Agent    string `json:"agent" jsonschema:"agent whose workspace holds the code to review; see list_agents"`
	Provider string `json:"provider" jsonschema:"reviewer provider to run with no fallback, e.g. claude, codex, or antigravity"`
	Prompt   string `json:"prompt" jsonschema:"what to review: repo path or branch, diff/commit range, context, and focus areas"`
	Label    string `json:"label,omitempty" jsonschema:"optional short label shown in the Running tab, e.g. pr-42 or auth-refactor"`
	Session  string `json:"session,omitempty" jsonschema:"optional review session name to continue a multi-round review with the same reviewer"`
}

type CrossReviewOut struct {
	Agent    string `json:"agent"`
	Provider string `json:"provider"`
	Review   string `json:"review"`
}

// BackgroundJob is the app job name for work handed off to its own session.
const BackgroundJob = store.BackgroundJob

type HandOffIn struct {
	Session string `json:"session,omitempty" jsonschema:"separate named work session; use a unique name for background work so it does not occupy the destination chat"`
	Agent   string `json:"agent" jsonschema:"agent to hand the task to; see list_agents"`
	Prompt  string `json:"prompt" jsonschema:"the task, with all the context the other agent needs"`
	To      string `json:"to" jsonschema:"contact who should receive that agent's reply, e.g. alex"`
	Fast    bool   `json:"fast,omitempty" jsonschema:"use the agent's faster, lower-cost model when configured; set true for lightweight lookups, status checks, or simple tasks, omit for coding, deep research, or complex work. If fast switches providers, it has separate conversation history, so keep fast consistent when continuing a named session or use a fresh session"`
}

type HandOffOut struct {
	TaskID string `json:"task_id,omitempty"`
	Queued bool   `json:"queued"`
	Target string `json:"target"`
}

// NewServer returns the MCP server with ganclaw's agent tools.
func NewServer(d Deps, version string) *mcp.Server {
	s := mcp.NewServer(&mcp.Implementation{Name: "ganclaw", Version: version}, nil)

	mcp.AddTool(s, &mcp.Tool{
		Name:        "list_agents",
		Description: "List the other agents you can ask or hand work to, and the contacts you can message.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, api.AgentsResponse, error) {
		out, err := d.Agents(ctx)
		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "send_message",
		Description: "Send a plain message to a person through a chat bot. Use for notifications; the message is delivered as written.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in SendIn) (*mcp.CallToolResult, SendOut, error) {
		if in.To == "" || in.Text == "" {
			return nil, SendOut{}, errors.New("to and text are required")
		}
		resp, err := d.Send(ctx, api.SendRequest{To: in.To, Via: in.Via, Text: in.Text})
		return nil, SendOut{Target: resp.Target}, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "ask_agent",
		Description: "Ask another agent a question or give it a task, and wait for its answer (can take minutes). Nothing is sent to anyone; the answer comes back to you.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in AskIn) (*mcp.CallToolResult, AskOut, error) {
		if in.Agent == "" || in.Prompt == "" {
			return nil, AskOut{}, errors.New("agent and prompt are required")
		}
		resp, err := d.Run(ctx, api.RunRequest{Agent: in.Agent, Prompt: in.Prompt, Session: in.Session, Fast: in.Fast, Source: "ask"})
		return nil, AskOut{Agent: in.Agent, Provider: resp.Provider, Answer: resp.Text}, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "cross_review",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
		Description: "Run a synchronous, read-only cross-model code review in an agent's workspace using a pinned provider (claude, codex, or antigravity) with no fallback and MCP tools disabled. Waits inside your turn (sharing your turn time budget) and returns the review directly while showing live progress in the Running tab. Fails instead of substituting another provider if the requested provider is unavailable.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in CrossReviewIn) (*mcp.CallToolResult, CrossReviewOut, error) {
		if d.Run == nil {
			return nil, CrossReviewOut{}, errors.New("agent runs unavailable")
		}
		agentName := strings.TrimSpace(in.Agent)
		prov := strings.TrimSpace(in.Provider)
		prompt := strings.TrimSpace(in.Prompt)
		label := strings.TrimSpace(in.Label)
		session := strings.TrimSpace(in.Session)
		if agentName == "" || prov == "" || prompt == "" {
			return nil, CrossReviewOut{}, errors.New("agent, provider, and prompt are required")
		}
		runLabel := prov
		if label != "" {
			runLabel = prov + ": " + label
		}
		resp, err := d.Run(ctx, api.RunRequest{
			Agent:    agentName,
			Prompt:   prompt,
			Session:  session,
			Provider: prov,
			ReadOnly: true,
			Source:   "review",
			Label:    runLabel,
		})
		if err != nil {
			return nil, CrossReviewOut{}, err
		}
		return nil, CrossReviewOut{Agent: agentName, Provider: resp.Provider, Review: resp.Text}, nil
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "hand_off",
		Description: "Hand a task to another agent; it works in the background and sends its reply straight to the contact. Returns immediately with queued=true and task_id; queued does not mean running. Use task_status for later status questions.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in HandOffIn) (*mcp.CallToolResult, HandOffOut, error) {
		if in.Agent == "" || in.Prompt == "" || in.To == "" {
			return nil, HandOffOut{}, errors.New("agent, prompt and to are required")
		}
		req := api.RunRequest{Agent: in.Agent, Prompt: in.Prompt, To: in.To, Session: in.Session, Async: true, Fast: in.Fast, Source: "handoff"}
		if in.Session != "" {
			// One "background" job in the app, not one per task; it also
			// tells drive mode the result isn't an answer to a question.
			req.Job = BackgroundJob
		}
		resp, err := d.Run(ctx, req)
		return nil, HandOffOut{TaskID: resp.TaskID, Queued: resp.Queued, Target: resp.Target}, err
	})
	mcp.AddTool(s, &mcp.Tool{Name: "task_status", Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true}, Description: "Read background task status by task_id. Omit task_id to discover the latest 50 tasks, optionally filtered by agent. Queued means waiting; running means the router is handling the turn, not continuous activity. Progress is the latest observed safe provider event, not reasoning or a guarantee of responsiveness. Completed includes reply delivery; failed after restart means outcome unknown."}, func(ctx context.Context, _ *mcp.CallToolRequest, in struct {
		TaskID string `json:"task_id,omitempty"`
		Agent  string `json:"agent,omitempty"`
	}) (*mcp.CallToolResult, api.TasksResponse, error) {
		if d.Tasks == nil {
			return nil, api.TasksResponse{}, errors.New("task tracking unavailable")
		}
		out, err := d.Tasks(ctx, in.TaskID, in.Agent)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "last_message",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
		Description: "Read the last message (or last N messages) from app conversation history, ordered oldest to newest. Defaults to count=1 (max 50). Optionally filter by agent thread; omit agent to read the most recent messages across all agent threads. Excludes scheduled job runs, private task mirrors, quiet system notices, and in-progress streaming placeholders.",
	}, func(ctx context.Context, req *mcp.CallToolRequest, in LastMessageIn) (*mcp.CallToolResult, api.MessagesResponse, error) {
		if d.Messages == nil {
			return nil, api.MessagesResponse{}, errors.New("message history unavailable")
		}
		agentName := strings.TrimSpace(in.Agent)
		if strings.Contains(agentName, ":") {
			return nil, api.MessagesResponse{}, errors.New("agent must be a bare agent name")
		}
		count := in.Count
		if count == 0 {
			if hasField(req, "count") {
				return nil, api.MessagesResponse{}, fmt.Errorf("count must be between 1 and %d", store.MaxRecentAppMessages)
			}
			count = 1
		}
		if count < 1 || count > store.MaxRecentAppMessages {
			return nil, api.MessagesResponse{}, fmt.Errorf("count must be between 1 and %d", store.MaxRecentAppMessages)
		}
		out, err := d.Messages(ctx, agentName, count)
		if err != nil {
			return nil, api.MessagesResponse{}, err
		}
		if out.Messages == nil {
			out.Messages = []store.AppMessage{}
		}
		return nil, out, nil
	})
	mcp.AddTool(s, &mcp.Tool{Name: "list_open_items", Description: "List persistent todos and external dependencies. Use done=true to find completed items.", Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true}}, func(ctx context.Context, _ *mcp.CallToolRequest, in struct {
		Done bool `json:"done,omitempty"`
	}) (*mcp.CallToolResult, struct {
		Items []store.OpenItem `json:"items"`
	}, error) {
		var out struct {
			Items []store.OpenItem `json:"items"`
		}
		if d.OpenItems == nil {
			return nil, out, errors.New("open items unavailable")
		}
		var err error
		out.Items, err = d.OpenItems(ctx, in.Done)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{Name: "save_open_item", Description: "Create or update a persistent next step. Use state todo, waiting, or done; waiting requires waiting_on. Optional agent links its conversation; setting follow_up (YYYY-MM-DD) with agent automatically schedules a 09:00 local reminder when the date is in the future and a delivery target is available (marking done, deleting, or clearing follow_up cancels it). Omit id to create (title required). To update, pass id plus only the fields to change: omitted fields keep their current values and an empty string clears one. Track concrete user actions and external dependencies; list first and keep existing items current rather than creating duplicates."}, func(ctx context.Context, _ *mcp.CallToolRequest, in SaveOpenItemIn) (*mcp.CallToolResult, store.OpenItem, error) {
		if d.SaveOpenItem == nil || d.OpenItem == nil {
			return nil, store.OpenItem{}, errors.New("open items unavailable")
		}
		var item store.OpenItem
		if in.ID != "" {
			var err error
			if item, err = d.OpenItem(ctx, in.ID); err != nil {
				return nil, store.OpenItem{}, err
			}
		}
		in.apply(&item)
		out, err := d.SaveOpenItem(ctx, item)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "schedule_followup",
		Description: "Schedule a one-shot delayed checkback or proactive reminder that wakes an agent and delivers its reply to a chat. Use this both when waiting on external work (CI runs, builds, deploys, TestFlight) AND proactively when a conversation implies a future commitment, deadline, or waiting-on check—without waiting for the user to ask. Provide either delay (30s to 180d) or at (YYYY-MM-DD, YYYY-MM-DD HH:MM, YYYY-MM-DDTHH:MM, or RFC3339 in local time), not both. Defaults to quiet=true so a wakeup that finds work still in progress or already resolved can reschedule/close and reply NO_REPLY without pinging the user.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in ScheduleFollowupIn) (*mcp.CallToolResult, store.Followup, error) {
		if d.ScheduleFollowup == nil {
			return nil, store.Followup{}, errors.New("follow-ups unavailable")
		}
		delayStr := strings.TrimSpace(in.Delay)
		atStr := strings.TrimSpace(in.At)
		if in.Agent == "" || in.To == "" || in.Prompt == "" {
			return nil, store.Followup{}, errors.New("agent, to, and prompt are required")
		}
		if delayStr == "" && atStr == "" {
			return nil, store.Followup{}, errors.New("delay or at is required")
		}
		if delayStr != "" && atStr != "" {
			return nil, store.Followup{}, errors.New("specify either delay or at, not both")
		}
		req := api.FollowupRequest{
			Agent:   in.Agent,
			To:      in.To,
			Via:     in.Via,
			Session: in.Session,
			Prompt:  in.Prompt,
			Quiet:   in.Quiet,
		}
		if delayStr != "" {
			delay, err := followup.ParseDelay(delayStr)
			if err != nil {
				return nil, store.Followup{}, err
			}
			req.DelaySeconds = int(delay.Seconds())
		} else {
			req.At = atStr
		}
		out, err := d.ScheduleFollowup(ctx, req)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "list_followups",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
		Description: "List scheduled follow-up checkbacks. Returns pending follow-ups by default; set all=true to include recent completed, failed, and cancelled ones.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in struct {
		Agent string `json:"agent,omitempty" jsonschema:"optional agent name filter"`
		All   bool   `json:"all,omitempty" jsonschema:"include recent completed, failed, and cancelled follow-ups"`
	}) (*mcp.CallToolResult, api.FollowupsResponse, error) {
		if d.Followups == nil {
			return nil, api.FollowupsResponse{}, errors.New("follow-ups unavailable")
		}
		items, err := d.Followups(ctx, in.Agent, in.All)
		return nil, api.FollowupsResponse{Followups: items}, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "cancel_followup",
		Description: "Cancel a pending scheduled follow-up by ID.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in struct {
		ID string `json:"id" jsonschema:"ID of the pending follow-up to cancel"`
	}) (*mcp.CallToolResult, store.Followup, error) {
		if d.CancelFollowup == nil {
			return nil, store.Followup{}, errors.New("follow-ups unavailable")
		}
		if in.ID == "" {
			return nil, store.Followup{}, errors.New("id is required")
		}
		out, err := d.CancelFollowup(ctx, in.ID)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "team_status",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
		Description: "Instant, read-only snapshot of direct reports' unread queues, pending approval buttons, active runs, and open items. Excludes ignored reports by default (listing their names under ignored_reports). Use this instead of ask_agent for status checks.",
	}, func(ctx context.Context, req *mcp.CallToolRequest, in TeamStatusIn) (*mcp.CallToolResult, api.TeamStatusResponse, error) {
		if d.TeamStatus == nil {
			return nil, api.TeamStatusResponse{}, errors.New("team status unavailable")
		}
		parent := strings.TrimSpace(in.Parent)
		agentName := strings.TrimSpace(in.Agent)
		if strings.Contains(parent, ":") || strings.Contains(agentName, ":") {
			return nil, api.TeamStatusResponse{}, errors.New("parent and agent must be bare agent names")
		}
		limit := in.Limit
		if limit == 0 {
			if hasField(req, "limit") {
				return nil, api.TeamStatusResponse{}, fmt.Errorf("limit must be between 1 and %d", store.MaxRecentAppMessages)
			}
			limit = 10
		}
		if limit < 1 || limit > store.MaxRecentAppMessages {
			return nil, api.TeamStatusResponse{}, fmt.Errorf("limit must be between 1 and %d", store.MaxRecentAppMessages)
		}
		out, err := d.TeamStatus(ctx, parent, agentName, in.IncludeIgnored, limit)
		if err != nil {
			return nil, api.TeamStatusResponse{}, err
		}
		if out.Reports == nil {
			out.Reports = []api.ReportStatus{}
		}
		return nil, out, nil
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "send_to_report",
		Description: "Post a directive from a manager/COO agent directly into a direct report's main app chat so the instruction and reply stay in that report's conversation history. Returns immediately once queued. By default (notify_parent=true), when the report finishes, ganclaw routes its reply back through the parent agent so you can relay it conversationally.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in SendToReportIn) (*mcp.CallToolResult, api.SendReportResponse, error) {
		if d.SendToReport == nil {
			return nil, api.SendReportResponse{}, errors.New("report messaging unavailable")
		}
		agentName := strings.TrimSpace(in.Agent)
		prompt := strings.TrimSpace(in.Prompt)
		from := strings.TrimSpace(in.From)
		if agentName == "" || prompt == "" {
			return nil, api.SendReportResponse{}, errors.New("agent and prompt are required")
		}
		if strings.Contains(agentName, ":") || strings.Contains(from, ":") {
			return nil, api.SendReportResponse{}, errors.New("agent and from must be bare agent names")
		}
		out, err := d.SendToReport(ctx, agentName, api.SendReportRequest{
			Prompt:       prompt,
			From:         from,
			ReplyTo:      in.ReplyTo,
			NotifyParent: in.NotifyParent,
		})
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "mark_report_read",
		Description: "Advance a direct report's shared read cursor through through_message_id once you have briefed the user on those messages (or the user asked to skip/clear them). Updates app unread counts live without swallowing newer messages that arrive later.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in MarkReportReadIn) (*mcp.CallToolResult, store.AppReadState, error) {
		if d.MarkReportRead == nil {
			return nil, store.AppReadState{}, errors.New("report read tracking unavailable")
		}
		agentName := strings.TrimSpace(in.Agent)
		if agentName == "" || strings.Contains(agentName, ":") {
			return nil, store.AppReadState{}, errors.New("agent must be a bare agent name")
		}
		if in.ThroughMessageID <= 0 {
			return nil, store.AppReadState{}, errors.New("through_message_id must be a positive message ID")
		}
		out, err := d.MarkReportRead(ctx, agentName, in.ThroughMessageID)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{
		Name:        "set_report_ignored",
		Description: "Temporarily exclude (ignored=true) or re-include (ignored=false) a direct report from its parent/COO's team pulse, status briefings, and completion callbacks. Persists without restarting ganclaw.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in SetReportIgnoredIn) (*mcp.CallToolResult, api.ReportIgnoredResponse, error) {
		if d.SetReportIgnored == nil {
			return nil, api.ReportIgnoredResponse{}, errors.New("report preferences unavailable")
		}
		agentName := strings.TrimSpace(in.Agent)
		if agentName == "" || strings.Contains(agentName, ":") {
			return nil, api.ReportIgnoredResponse{}, errors.New("agent must be a bare agent name")
		}
		out, err := d.SetReportIgnored(ctx, agentName, in.Ignored)
		return nil, out, err
	})
	return s
}

// LastMessageIn uses plain int rather than *int so MCP JSON Schema emits
// type "integer" instead of a nullable union; hasField distinguishes an
// explicit 0 from an omitted count.
type LastMessageIn struct {
	Agent string `json:"agent,omitempty" jsonschema:"optional agent thread name (see list_agents); omit to return the most recent app messages across all agent threads"`
	Count int    `json:"count,omitempty" jsonschema:"number of recent messages to return; defaults to 1 (max 50)"`
}

type TeamStatusIn struct {
	Parent         string `json:"parent,omitempty" jsonschema:"optional manager/COO agent name to filter direct reports"`
	Agent          string `json:"agent,omitempty" jsonschema:"optional single report agent name to inspect"`
	IncludeIgnored bool   `json:"include_ignored,omitempty" jsonschema:"include temporarily ignored reports in the reports list; defaults to false"`
	Limit          int    `json:"limit,omitempty" jsonschema:"max unread messages per report; defaults to 10 (max 50)"`
}

type SendToReportIn struct {
	Agent        string `json:"agent" jsonschema:"direct report agent name to message"`
	Prompt       string `json:"prompt" jsonschema:"instruction or message to post into that report's main app chat"`
	From         string `json:"from,omitempty" jsonschema:"optional manager/COO agent name (defaults to the report's configured parent)"`
	ReplyTo      int64  `json:"reply_to,omitempty" jsonschema:"optional message ID in the report's thread being answered (e.g. an approval button message)"`
	NotifyParent *bool  `json:"notify_parent,omitempty" jsonschema:"route the report's finished reply back through the parent agent; defaults to true"`
}

type MarkReportReadIn struct {
	Agent            string `json:"agent" jsonschema:"direct report agent name"`
	ThroughMessageID int64  `json:"through_message_id" jsonschema:"exact message ID in the report's thread up to which messages have been briefed or cleared"`
}

type SetReportIgnoredIn struct {
	Agent   string `json:"agent" jsonschema:"direct report agent name"`
	Ignored bool   `json:"ignored" jsonschema:"true to exclude this report from COO briefings and callbacks for now; false to include it again"`
}

func hasField(req *mcp.CallToolRequest, field string) bool {
	if req == nil || req.Params == nil || len(req.Params.Arguments) == 0 {
		return false
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(req.Params.Arguments, &raw); err != nil {
		return false
	}
	_, ok := raw[field]
	return ok
}

type ScheduleFollowupIn struct {
	Agent   string `json:"agent" jsonschema:"agent to wake up; see list_agents"`
	To      string `json:"to" jsonschema:"recipient chat: a contact name such as alex, app:<agent>, or telegram:<bot>:<chat>"`
	Via     string `json:"via,omitempty" jsonschema:"bot override when addressing a contact"`
	Session string `json:"session,omitempty" jsonschema:"optional separate named session; leave empty to continue the destination chat's conversation"`
	Delay   string `json:"delay,omitempty" jsonschema:"relative wait before waking up, e.g. 30s, 2m, 1h, 14d (between 30s and 180d); mutually exclusive with at"`
	At      string `json:"at,omitempty" jsonschema:"wall-clock time in local timezone or RFC3339, e.g. 2026-12-20 (defaults to 09:00), 2026-12-20 14:30, 2026-12-20T14:30, or 2026-12-20T09:00:00-05:00 (between 30s and 180d from now); mutually exclusive with delay"`
	Prompt  string `json:"prompt" jsonschema:"what to check or remind the user about when waking up; include IDs, repo, and context"`
	Quiet   *bool  `json:"quiet,omitempty" jsonschema:"suppress NO_REPLY answers and typing/streaming; defaults to true"`
}

// SaveOpenItemIn uses pointers so an update can tell omitted fields (kept)
// from empty ones (cleared).
type SaveOpenItemIn struct {
	ID        string  `json:"id,omitempty"`
	Title     *string `json:"title,omitempty"`
	State     *string `json:"state,omitempty"`
	WaitingOn *string `json:"waiting_on,omitempty"`
	Agent     *string `json:"agent,omitempty"`
	FollowUp  *string `json:"follow_up,omitempty"`
}

func (in SaveOpenItemIn) apply(item *store.OpenItem) {
	for _, f := range []struct {
		src *string
		dst *string
	}{{in.Title, &item.Title}, {in.State, &item.State}, {in.WaitingOn, &item.WaitingOn}, {in.Agent, &item.Agent}, {in.FollowUp, &item.FollowUp}} {
		if f.src != nil {
			*f.dst = *f.src
		}
	}
}
