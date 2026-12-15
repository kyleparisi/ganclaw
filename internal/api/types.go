// Package api is ganclaw's local HTTP+JSON API, served on a Unix socket.
// Schedulers and scripts use it (usually through the CLI) to send messages
// and run agents.
package api

import (
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// SendRequest delivers a plain message, no agent involved.
type SendRequest struct {
	// Job lists an app notification as a run of this scheduled job (the
	// same name a run's Session uses).
	Job string `json:"job,omitempty"`
	// Failed marks that job run as failed in the app.
	Failed bool `json:"failed,omitempty"`
	// To is a contact name or a raw address "telegram:<bot>:<chat>".
	To string `json:"to"`
	// Via picks the bot, overriding the contact's default_bot.
	Via            string `json:"via,omitempty"`
	Text           string `json:"text"`
	IdempotencyKey string `json:"idempotency_key,omitempty"`
}

type SendResponse struct {
	OK       bool   `json:"ok"`
	Target   string `json:"target"`
	Replayed bool   `json:"replayed,omitempty"`
}

// RunRequest runs one agent turn.
type RunRequest struct {
	Agent  string `json:"agent"`
	Prompt string `json:"prompt"`
	// To, if set, streams the reply to that address and continues that
	// chat's conversation, so the recipient can reply with context.
	To  string `json:"to,omitempty"`
	Via string `json:"via,omitempty"`
	// Session names a conversation so later runs with the same name share
	// context. Without To, empty means a one-off run. With To, empty means
	// the chat's own conversation; a name keeps the work separate while
	// still delivering the reply to the chat.
	Session string `json:"session,omitempty"`
	// Job lists an app-delivered run under this job name instead of
	// Session's (hand_off groups all background work under one name).
	Job            string `json:"job,omitempty"`
	TimeoutSeconds int    `json:"timeout_seconds,omitempty"`
	IdempotencyKey string `json:"idempotency_key,omitempty"`
	// Quiet delivers the reply without streaming, and not at all if the
	// agent answers exactly NO_REPLY (or HEARTBEAT_OK). Errors are still
	// delivered.
	Quiet bool `json:"quiet,omitempty"`
	// Heartbeat appends the tasks in the agent's HEARTBEAT.md, if any.
	Heartbeat bool `json:"heartbeat,omitempty"`
	// Async queues the run and returns immediately with queued=true.
	Async bool `json:"async,omitempty"`
	// Fast prefers the agent's faster/lower-cost drive provider and model
	// overrides when configured, falling back to normal defaults otherwise.
	// If the drive override selects a different provider, that provider keeps
	// its own session history, so callers continuing a named session should
	// keep Fast consistent across turns.
	Fast bool `json:"fast,omitempty"`
	// Source classifies the caller for live run visibility (e.g. "ask", "handoff", "followup", "review").
	Source string `json:"source,omitempty"`
	// Provider pins the turn to one configured provider (e.g. "claude", "codex",
	// "antigravity") with no fallback.
	Provider string `json:"provider,omitempty"`
	// ReadOnly forces read-only / plan mode and disables MCP servers.
	ReadOnly bool `json:"read_only,omitempty"`
	// Label is an optional safe label shown in live run activity views.
	Label string `json:"label,omitempty"`
}

type RunResponse struct {
	TaskID   string `json:"task_id,omitempty"`
	OK       bool   `json:"ok"`
	Provider string `json:"provider"`
	Text     string `json:"text"`
	Target   string `json:"target,omitempty"`
	Queued   bool   `json:"queued,omitempty"`
	Replayed bool   `json:"replayed,omitempty"`
}

// AgentsResponse lists what API callers can address.
type AgentsResponse struct {
	Agents   []AgentInfo `json:"agents"`
	Contacts []string    `json:"contacts"`
}

type AgentInfo struct {
	Name    string   `json:"name"`
	Bot     string   `json:"bot,omitempty"` // bot that delivers this agent's replies
	Parent  string   `json:"parent,omitempty"`
	Reports []string `json:"reports,omitempty"`
	Ignored bool     `json:"ignored,omitempty"`
}

// HealthResponse is GET /v1/health: everything a monitor needs.
type HealthResponse struct {
	Version   string            `json:"version"`
	Providers []provider.Status `json:"providers"`
	Bots      []BotHealth       `json:"bots"`
	Probes    []ProbeResult     `json:"probes"`
	// ActiveTurns is how many agent turns are running, so maintenance can
	// wait for a quiet moment.
	ActiveTurns int `json:"active_turns"`
}

type BotHealth struct {
	Name     string    `json:"name"`
	Running  bool      `json:"running"`
	LastPoll time.Time `json:"last_poll"`
	LastErr  string    `json:"last_error,omitempty"`
}

// ProbeResult is one configured HTTP check, made by the gateway (as its
// service user) when health is requested.
type ProbeResult struct {
	Name  string `json:"name"`
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

// PairRequest asks for a code that pairs a phone with the app channel.
type PairRequest struct {
	Name string `json:"name"`
}

type PairResponse struct {
	Code      string    `json:"code"`
	ExpiresAt time.Time `json:"expires_at"`
	// URL is the server the phone should connect to, if configured.
	URL string `json:"url,omitempty"`
	// Link opens the app with both filled in, e.g. as a QR code.
	Link string `json:"link,omitempty"`
}

// DeviceInfo is a paired phone.
type DeviceInfo struct {
	ID       string     `json:"id"`
	Name     string     `json:"name"`
	Created  time.Time  `json:"created_at"`
	LastSeen *time.Time `json:"last_seen,omitempty"`
}

// Error is an API error. Code is stable and machine-readable.
type Error struct {
	Status  int    `json:"-"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *Error) Error() string { return e.Code + ": " + e.Message }

type errorResponse struct {
	OK    bool   `json:"ok"`
	Error *Error `json:"error"`
}

// Error codes.
const (
	CodeBadRequest     = "bad_request"
	CodeUnknownContact = "unknown_contact"
	CodeUnknownBot     = "unknown_bot"
	CodeUnknownAgent   = "unknown_agent"
	CodeNotFound       = "not_found"
	CodeConflict       = "conflict"
	CodeInProgress     = "in_progress"
	CodeBusy           = "busy"
	CodeUnavailable    = "unavailable"
	CodeTimeout        = "timeout"
	CodeFailed         = "failed"
	CodeNoServer       = "no_server" // client side: the socket isn't reachable
)

var codeStatus = map[string]int{
	CodeBadRequest:     http.StatusBadRequest,
	CodeUnknownContact: http.StatusNotFound,
	CodeUnknownBot:     http.StatusNotFound,
	CodeUnknownAgent:   http.StatusNotFound,
	CodeNotFound:       http.StatusNotFound,
	CodeConflict:       http.StatusConflict,
	CodeInProgress:     http.StatusConflict,
	CodeBusy:           http.StatusTooManyRequests,
	CodeUnavailable:    http.StatusServiceUnavailable,
	CodeTimeout:        http.StatusGatewayTimeout,
	CodeFailed:         http.StatusInternalServerError,
}

// Errorf builds an Error with the status for its code.
func Errorf(code, format string, args ...any) *Error {
	status, ok := codeStatus[code]
	if !ok {
		status = http.StatusInternalServerError
	}
	return &Error{Status: status, Code: code, Message: fmt.Sprintf(format, args...)}
}

// Target is a resolved address.
type Target struct {
	Channel string // "telegram" or "app"
	// Bot is the Telegram bot; for the app channel, the agent whose thread
	// receives the message.
	Bot  string
	Chat int64
}

func (t Target) String() string {
	if t.Channel == "app" {
		return "app:" + t.Bot
	}
	return fmt.Sprintf("%s:%s:%d", t.Channel, t.Bot, t.Chat)
}

// ParseAddress parses "telegram:<bot>:<chat>" or "app:<agent>".
func ParseAddress(s string) (Target, bool) {
	if agent, ok := strings.CutPrefix(s, "app:"); ok {
		if agent == "" || strings.Contains(agent, ":") {
			return Target{}, false
		}
		return Target{Channel: "app", Bot: agent}, true
	}
	parts := strings.Split(s, ":")
	if len(parts) != 3 || parts[0] != "telegram" || parts[1] == "" {
		return Target{}, false
	}
	chat, err := strconv.ParseInt(parts[2], 10, 64)
	if err != nil {
		return Target{}, false
	}
	return Target{Channel: "telegram", Bot: parts[1], Chat: chat}, true
}

type TasksResponse struct {
	Tasks []store.Task `json:"tasks"`
}

type MessagesResponse struct {
	Messages  []store.AppMessage `json:"messages"`
	Truncated bool               `json:"truncated,omitempty"`
}

// FollowupRequest schedules a one-shot delayed checkback or reminder for an agent.
// Provide either DelaySeconds or At (wall-clock time), not both.
type FollowupRequest struct {
	Agent          string `json:"agent"`
	To             string `json:"to"`
	Via            string `json:"via,omitempty"`
	Session        string `json:"session,omitempty"`
	Prompt         string `json:"prompt"`
	DelaySeconds   int    `json:"delay_seconds,omitempty"`
	At             string `json:"at,omitempty"`
	IdempotencyKey string `json:"idempotency_key,omitempty"`
	// Quiet suppresses typing, streaming, and NO_REPLY answers. Defaults to true when omitted.
	Quiet *bool `json:"quiet,omitempty"`
}

type FollowupsResponse struct {
	Followups []store.Followup `json:"followups"`
}

// TeamStatusResponse is GET /v1/team/status: a zero-LLM snapshot of direct
// reports' unread queues, active runs, pending approvals, and open items.
type TeamStatusResponse struct {
	Parent         string         `json:"parent,omitempty"`
	Reports        []ReportStatus `json:"reports"`
	IgnoredReports []string       `json:"ignored_reports,omitempty"`
}

type ReportStatus struct {
	Agent          string             `json:"agent"`
	Parent         string             `json:"parent"`
	Ignored        bool               `json:"ignored,omitempty"`
	Working        bool               `json:"working"`
	StateDetail    string             `json:"state_detail,omitempty"`
	ActiveRuns     []router.ActiveRun `json:"active_runs,omitempty"`
	LastReadID     int64              `json:"last_read_id"`
	UnreadCount    int                `json:"unread_count"`
	NeedsYou       bool               `json:"needs_you,omitempty"`
	PendingActions []string           `json:"pending_actions,omitempty"`
	LastMessage    *store.AppMessage  `json:"last_message,omitempty"`
	UnreadMessages []store.AppMessage `json:"unread_messages,omitempty"`
	OpenItems      []store.OpenItem   `json:"open_items,omitempty"`
	Truncated      bool               `json:"truncated,omitempty"`
}

// SendReportRequest dispatches a directive from a parent/COO agent into a
// direct report's main app conversation.
type SendReportRequest struct {
	Prompt       string `json:"prompt"`
	From         string `json:"from,omitempty"`
	ReplyTo      int64  `json:"reply_to,omitempty"`
	NotifyParent *bool  `json:"notify_parent,omitempty"`
}

type SendReportResponse struct {
	OK            bool   `json:"ok"`
	Agent         string `json:"agent"`
	Parent        string `json:"parent"`
	MessageID     int64  `json:"message_id"`
	Queued        bool   `json:"queued"`
	ReportIgnored bool   `json:"report_ignored,omitempty"`
}

type MarkReportReadRequest struct {
	ThroughMessageID int64 `json:"through_message_id"`
}

type SetReportIgnoredRequest struct {
	Ignored bool `json:"ignored"`
}

type ReportIgnoredResponse struct {
	OK      bool   `json:"ok"`
	Agent   string `json:"agent"`
	Parent  string `json:"parent"`
	Ignored bool   `json:"ignored"`
}
