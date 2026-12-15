package api

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/kyleparisi/ganclaw/internal/followup"
	"github.com/kyleparisi/ganclaw/internal/logx"
	"github.com/kyleparisi/ganclaw/internal/openitems"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// Server handles API requests. Behaviour comes from its function fields.
type Server struct {
	Resolve func(to, via string) (Target, error)
	// Send delivers text to t.
	Send func(ctx context.Context, t Target, text string) error
	// SendJob records text in the app as a run of a scheduled job.
	SendJob func(ctx context.Context, t Target, text, job string, failed bool) error
	// Run executes an agent turn, delivering to t if non-nil. It returns
	// an *Error for requests that can't start (unknown agent, busy).
	Run func(ctx context.Context, req RunRequest, t *Target) (router.TurnResult, error)
	// Status reports provider availability.
	Status func(ctx context.Context) []provider.Status
	// AgentBot returns the bot that belongs to an agent ("" if none). Runs
	// addressed to a contact are delivered through the agent's own bot
	// unless the request names one with Via. Optional.
	AgentBot func(agent string) string
	// Agents lists agents and contacts for GET /v1/agents. Optional.
	Agents func(ctx context.Context) AgentsResponse
	// Health reports providers, bots and probes for GET /v1/health.
	// Optional.
	Health func(ctx context.Context) HealthResponse
	// Pair, Devices and Unpair manage phones paired with the app channel.
	// Optional; without them those routes report the channel is off.
	Pair    func(ctx context.Context, name string) (PairResponse, error)
	Devices func(ctx context.Context) ([]DeviceInfo, error)
	Unpair  func(ctx context.Context, id string) error
	// Follow-up checkbacks. Optional; without them follow-up routes report unavailable.
	ScheduleFollowup func(ctx context.Context, req FollowupRequest, t Target) (store.Followup, error)
	Followups        func(ctx context.Context, agent string, all bool) ([]store.Followup, error)
	CancelFollowup   func(ctx context.Context, id string) (store.Followup, error)
	// Managed team / COO routes. Optional; without them team routes report unavailable.
	TeamStatus       func(ctx context.Context, parent, agent string, includeIgnored bool, limit int) (TeamStatusResponse, error)
	SendToReport     func(ctx context.Context, agent string, req SendReportRequest) (SendReportResponse, error)
	MarkReportRead   func(ctx context.Context, agent string, throughMessageID int64) (store.AppReadState, error)
	SetReportIgnored func(ctx context.Context, agent string, ignored bool) (ReportIgnoredResponse, error)
	// Store holds idempotency keys. Optional; without it keys are ignored.
	Store         *store.Store
	OpenItemHooks openitems.Hooks
	// Location resolves wall-clock "at" follow-up timestamps; defaults to time.Local.
	Location *time.Location
	// Now defaults to time.Now.
	Now    func() time.Time
	Logger *slog.Logger
}

const (
	maxBody               = 1 << 20
	maxMessageTextBytes   = 16 << 10
	maxMessagesTotalBytes = 128 << 10
)

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/send", s.handleSend)
	mux.HandleFunc("POST /v1/run", s.handleRun)
	mux.HandleFunc("GET /v1/status", s.handleStatus)
	openitems.RegisterWithHooks(mux, "/v1/open-items", s.Store, s.OpenItemHooks)
	mux.HandleFunc("GET /v1/tasks", s.handleTasks)
	mux.HandleFunc("GET /v1/tasks/{id}", s.handleTasks)
	mux.HandleFunc("GET /v1/messages", s.handleMessages)
	mux.HandleFunc("POST /v1/followups", s.handleScheduleFollowup)
	mux.HandleFunc("GET /v1/followups", s.handleListFollowups)
	mux.HandleFunc("DELETE /v1/followups/{id}", s.handleCancelFollowup)
	mux.HandleFunc("GET /v1/agents", s.handleAgents)
	mux.HandleFunc("GET /v1/team/status", s.handleTeamStatus)
	mux.HandleFunc("POST /v1/reports/{agent}/send", s.handleSendToReport)
	mux.HandleFunc("PUT /v1/reports/{agent}/read", s.handleMarkReportRead)
	mux.HandleFunc("PUT /v1/reports/{agent}/ignored", s.handleSetReportIgnored)
	mux.HandleFunc("GET /v1/health", s.handleHealth)
	mux.HandleFunc("POST /v1/app/pair", s.handlePair)
	mux.HandleFunc("GET /v1/app/devices", s.handleDevices)
	mux.HandleFunc("DELETE /v1/app/devices/{id}", s.handleUnpair)
	return mux
}

// Serve listens on a Unix socket until ctx is cancelled. The socket is
// chmod 0600; put it in a directory only the service user can enter (the
// default, <state_dir>, is 0700) so there is no window where others can
// connect.
func (s *Server) Serve(ctx context.Context, socket string) error {
	if err := removeStale(socket); err != nil {
		return err
	}
	ln, err := net.Listen("unix", socket)
	if err != nil {
		return fmt.Errorf("api listen %s: %w", socket, err)
	}
	if err := os.Chmod(socket, 0o600); err != nil {
		ln.Close()
		return err
	}
	srv := &http.Server{Handler: s.Handler(), ReadHeaderTimeout: 10 * time.Second}
	ln = &peerCheckListener{Listener: ln, allow: allowedUIDs(), log: logx.OrDiscard(s.Logger)}
	go func() {
		<-ctx.Done()
		sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(sctx)
	}()
	logx.OrDiscard(s.Logger).Info("api listening", "socket", socket)
	err = srv.Serve(ln)
	os.Remove(socket)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// removeStale deletes a leftover socket file if nothing is listening on it.
func removeStale(socket string) error {
	if _, err := os.Stat(socket); errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if c, err := net.DialTimeout("unix", socket, time.Second); err == nil {
		c.Close()
		return fmt.Errorf("api socket %s is already in use", socket)
	}
	return os.Remove(socket)
}

func (s *Server) handleSend(w http.ResponseWriter, r *http.Request) {
	var req SendRequest
	if !decode(w, r, &req) {
		return
	}
	if req.Text == "" {
		writeErr(w, Errorf(CodeBadRequest, "text is required"))
		return
	}
	req.Job = strings.TrimSpace(req.Job)
	if req.Failed && req.Job == "" {
		writeErr(w, Errorf(CodeBadRequest, "failed requires a job"))
		return
	}
	s.idempotent(w, r, req.IdempotencyKey, func() (any, error) {
		t, err := s.Resolve(req.To, req.Via)
		if err != nil {
			return nil, err
		}
		if req.Job != "" && (t.Channel != "app" || s.SendJob == nil) {
			return nil, Errorf(CodeBadRequest, "job requires an app destination")
		}
		if req.Job != "" {
			err = s.SendJob(r.Context(), t, req.Text, req.Job, req.Failed)
		} else {
			err = s.Send(r.Context(), t, req.Text)
		}
		if err != nil {
			return nil, Errorf(CodeFailed, "send to %s: %v", t, err)
		}
		logx.OrDiscard(s.Logger).Info("api send", "target", t.String(), "job", req.Job, "failed", req.Failed, "text_len", len(req.Text))
		return SendResponse{OK: true, Target: t.String()}, nil
	})
}

func (s *Server) handleRun(w http.ResponseWriter, r *http.Request) {
	var req RunRequest
	if !decode(w, r, &req) {
		return
	}
	switch {
	case req.Agent == "":
		writeErr(w, Errorf(CodeBadRequest, "agent is required"))
		return
	case req.Prompt == "":
		writeErr(w, Errorf(CodeBadRequest, "prompt is required"))
		return
	}
	s.idempotent(w, r, req.IdempotencyKey, func() (any, error) {
		ctx := r.Context()
		if req.TimeoutSeconds > 0 {
			var cancel context.CancelFunc
			ctx, cancel = context.WithTimeout(ctx, time.Duration(req.TimeoutSeconds)*time.Second)
			defer cancel()
		}
		var target *Target
		if req.To != "" {
			via := req.Via
			if _, raw := ParseAddress(req.To); !raw && via == "" && s.AgentBot != nil {
				via = s.AgentBot(req.Agent)
			}
			t, err := s.Resolve(req.To, via)
			if err != nil {
				return nil, err
			}
			target = &t
		}
		start := time.Now()
		res, err := s.Run(ctx, req, target)
		if err != nil {
			return nil, err
		}
		resp := RunResponse{TaskID: res.TaskID, OK: true, Provider: res.Provider, Text: res.Text}
		if target != nil {
			resp.Target = target.String()
		}
		if req.Async {
			logx.OrDiscard(s.Logger).Info("api run queued", "agent", req.Agent, "delivered", target != nil)
			resp.Queued = true
			return resp, nil
		}
		logx.OrDiscard(s.Logger).Info("api run", "agent", req.Agent, "provider", res.Provider, "delivered", target != nil, "duration", time.Since(start), "err", res.Err)
		if res.Err != nil {
			return nil, runError(ctx, res)
		}
		return resp, nil
	})
}

func runError(ctx context.Context, res router.TurnResult) *Error {
	switch {
	case errors.Is(res.Err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded):
		return Errorf(CodeTimeout, "%s", res.Text)
	case errors.Is(res.Err, provider.ErrUnavailable):
		return Errorf(CodeUnavailable, "%s", res.Text)
	default:
		return Errorf(CodeFailed, "%s", res.Text)
	}
}

func (s *Server) handleAgents(w http.ResponseWriter, r *http.Request) {
	if s.Agents == nil {
		writeJSON(w, http.StatusOK, AgentsResponse{})
		return
	}
	writeJSON(w, http.StatusOK, s.Agents(r.Context()))
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if s.Health == nil {
		writeJSON(w, http.StatusOK, HealthResponse{})
		return
	}
	writeJSON(w, http.StatusOK, s.Health(r.Context()))
}

func (s *Server) appOff(w http.ResponseWriter) bool {
	if s.Pair == nil || s.Devices == nil || s.Unpair == nil {
		writeErr(w, Errorf(CodeBadRequest, "the app channel is off; set [app] listen in the config"))
		return true
	}
	return false
}

func (s *Server) handlePair(w http.ResponseWriter, r *http.Request) {
	if s.appOff(w) {
		return
	}
	var req PairRequest
	if !decode(w, r, &req) {
		return
	}
	respond(w, func() (any, error) { return s.Pair(r.Context(), req.Name) })
}

func (s *Server) handleDevices(w http.ResponseWriter, r *http.Request) {
	if s.appOff(w) {
		return
	}
	respond(w, func() (any, error) {
		d, err := s.Devices(r.Context())
		if d == nil {
			d = []DeviceInfo{}
		}
		return map[string]any{"devices": d}, err
	})
}

func (s *Server) handleUnpair(w http.ResponseWriter, r *http.Request) {
	if s.appOff(w) {
		return
	}
	respond(w, func() (any, error) {
		return map[string]any{"ok": true}, s.Unpair(r.Context(), r.PathValue("id"))
	})
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "providers": s.Status(r.Context())})
}

// idempotent runs do once per key. A repeated key returns the stored
// response with replayed=true, or in_progress while the first is running.
// Failed attempts release the key so they can be retried.
func (s *Server) idempotent(w http.ResponseWriter, r *http.Request, key string, do func() (any, error)) {
	if key == "" || s.Store == nil {
		respond(w, do)
		return
	}
	ctx := context.WithoutCancel(r.Context())
	claimed, stored, err := s.Store.Claim(ctx, key)
	switch {
	case err != nil:
		writeErr(w, Errorf(CodeFailed, "idempotency: %v", err))
		return
	case !claimed && stored == nil:
		writeErr(w, Errorf(CodeInProgress, "a request with idempotency key %q is still running", key))
		return
	case !claimed:
		var body map[string]any
		if json.Unmarshal(stored, &body) != nil {
			body = map[string]any{"ok": true}
		}
		body["replayed"] = true
		writeJSON(w, http.StatusOK, body)
		return
	}
	body, err := do()
	if err != nil {
		_ = s.Store.Release(ctx, key)
		writeErr(w, err)
		return
	}
	data, _ := json.Marshal(body)
	if err := s.Store.Complete(ctx, key, data); err != nil {
		logx.OrDiscard(s.Logger).Error("idempotency complete", "err", err)
	}
	writeJSON(w, http.StatusOK, body)
}

func respond(w http.ResponseWriter, do func() (any, error)) {
	body, err := do()
	if err != nil {
		writeErr(w, err)
		return
	}
	writeJSON(w, http.StatusOK, body)
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	dec := json.NewDecoder(io.LimitReader(r.Body, maxBody))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		writeErr(w, Errorf(CodeBadRequest, "invalid JSON: %v", err))
		return false
	}
	return true
}

func writeErr(w http.ResponseWriter, err error) {
	var e *Error
	if !errors.As(err, &e) {
		e = Errorf(CodeFailed, "%v", err)
	}
	writeJSON(w, e.Status, errorResponse{OK: false, Error: e})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func (s *Server) handleTasks(w http.ResponseWriter, r *http.Request) {
	if s.Store == nil {
		writeErr(w, Errorf(CodeUnavailable, "task tracking unavailable"))
		return
	}
	if id := r.PathValue("id"); id != "" {
		task, err := s.Store.Task(r.Context(), id)
		if errors.Is(err, sql.ErrNoRows) {
			writeJSON(w, http.StatusNotFound, errorResponse{Error: &Error{Code: "unknown_task", Message: "task not found"}})
			return
		}
		if err != nil {
			writeErr(w, Errorf(CodeFailed, "task lookup failed"))
			return
		}
		writeJSON(w, http.StatusOK, task)
		return
	}
	tasks, err := s.Store.RecentTasks(r.Context(), r.URL.Query().Get("agent"))
	if err != nil {
		writeErr(w, Errorf(CodeFailed, "task lookup failed"))
		return
	}
	writeJSON(w, http.StatusOK, TasksResponse{Tasks: tasks})
}

func (s *Server) handleMessages(w http.ResponseWriter, r *http.Request) {
	if s.Store == nil {
		writeErr(w, Errorf(CodeUnavailable, "message history unavailable"))
		return
	}
	agent := strings.TrimSpace(r.URL.Query().Get("agent"))
	if strings.Contains(agent, ":") {
		writeErr(w, Errorf(CodeBadRequest, "agent must be a bare agent name"))
		return
	}
	limit := 1
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > store.MaxRecentAppMessages {
			writeErr(w, Errorf(CodeBadRequest, "limit must be an integer between 1 and %d", store.MaxRecentAppMessages))
			return
		}
		limit = n
	}
	msgs, err := s.Store.RecentAppMessages(r.Context(), agent, limit)
	if err != nil {
		writeErr(w, Errorf(CodeFailed, "message lookup failed"))
		return
	}
	if msgs == nil {
		msgs = []store.AppMessage{}
	}
	msgs, truncated := boundMessages(msgs, maxMessageTextBytes, maxMessagesTotalBytes)
	writeJSON(w, http.StatusOK, MessagesResponse{Messages: msgs, Truncated: truncated})
}

// boundMessages caps individual message text and total response text bytes so
// large histories stay well within maxBody and agent context limits. Input and
// output are ordered oldest first; newest messages take priority if totalBytes
// is exceeded.
func boundMessages(msgs []store.AppMessage, maxPerMessage, maxTotal int) ([]store.AppMessage, bool) {
	if len(msgs) == 0 {
		return msgs, false
	}
	const suffix = "\n… [truncated]"
	truncated := false
	total := 0
	keepFrom := len(msgs)
	for i := len(msgs) - 1; i >= 0; i-- {
		if len(msgs[i].Text) > maxPerMessage {
			msgs[i].Text = truncateUTF8Bytes(msgs[i].Text, maxPerMessage) + suffix
			truncated = true
		}
		// Always keep the newest message even if its truncated text plus suffix
		// slightly exceeds maxTotal.
		if keepFrom < len(msgs) && total+len(msgs[i].Text) > maxTotal {
			truncated = true
			break
		}
		total += len(msgs[i].Text)
		keepFrom = i
	}
	return msgs[keepFrom:], truncated
}

func truncateUTF8Bytes(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	n := maxBytes
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

func (s *Server) handleScheduleFollowup(w http.ResponseWriter, r *http.Request) {
	if s.ScheduleFollowup == nil {
		writeErr(w, Errorf(CodeUnavailable, "follow-ups unavailable"))
		return
	}
	var req FollowupRequest
	if !decode(w, r, &req) {
		return
	}
	req.Agent = strings.TrimSpace(req.Agent)
	req.To = strings.TrimSpace(req.To)
	req.Via = strings.TrimSpace(req.Via)
	req.Session = strings.TrimSpace(req.Session)
	req.Prompt = strings.TrimSpace(req.Prompt)
	req.At = strings.TrimSpace(req.At)
	switch {
	case req.Agent == "":
		writeErr(w, Errorf(CodeBadRequest, "agent is required"))
		return
	case req.To == "":
		writeErr(w, Errorf(CodeBadRequest, "to is required"))
		return
	case req.Prompt == "":
		writeErr(w, Errorf(CodeBadRequest, "prompt is required"))
		return
	case req.At != "" && req.DelaySeconds != 0:
		writeErr(w, Errorf(CodeBadRequest, "specify either delay_seconds or at, not both"))
		return
	case req.At == "" && req.DelaySeconds == 0:
		writeErr(w, Errorf(CodeBadRequest, "delay_seconds or at is required"))
		return
	}
	if req.Quiet == nil {
		quiet := true
		req.Quiet = &quiet
	}
	s.idempotent(w, r, req.IdempotencyKey, func() (any, error) {
		if req.At != "" {
			nowFn := s.Now
			if nowFn == nil {
				nowFn = time.Now
			}
			dueAt, err := followup.ParseAt(req.At, nowFn(), s.Location)
			if err != nil {
				return nil, Errorf(CodeBadRequest, "%s", err.Error())
			}
			req.At = dueAt.UTC().Format(time.RFC3339Nano)
		} else if _, err := followup.ValidateDelaySeconds(req.DelaySeconds); err != nil {
			return nil, Errorf(CodeBadRequest, "%s", err.Error())
		}
		via := req.Via
		if _, raw := ParseAddress(req.To); !raw && via == "" && s.AgentBot != nil {
			via = s.AgentBot(req.Agent)
		}
		target, err := s.Resolve(req.To, via)
		if err != nil {
			return nil, err
		}
		f, err := s.ScheduleFollowup(r.Context(), req, target)
		if err != nil {
			return nil, mapFollowupErr(err)
		}
		logx.OrDiscard(s.Logger).Info("api followup scheduled", "id", f.ID, "agent", f.Agent, "target", f.To, "due_at", f.DueAt)
		return f, nil
	})
}

func (s *Server) handleListFollowups(w http.ResponseWriter, r *http.Request) {
	if s.Followups == nil {
		writeErr(w, Errorf(CodeUnavailable, "follow-ups unavailable"))
		return
	}
	respond(w, func() (any, error) {
		items, err := s.Followups(r.Context(), r.URL.Query().Get("agent"), r.URL.Query().Get("all") == "true")
		if err != nil {
			return nil, mapFollowupErr(err)
		}
		if items == nil {
			items = []store.Followup{}
		}
		return FollowupsResponse{Followups: items}, nil
	})
}

func (s *Server) handleCancelFollowup(w http.ResponseWriter, r *http.Request) {
	if s.CancelFollowup == nil {
		writeErr(w, Errorf(CodeUnavailable, "follow-ups unavailable"))
		return
	}
	id := r.PathValue("id")
	respond(w, func() (any, error) {
		f, err := s.CancelFollowup(r.Context(), id)
		if err != nil {
			return nil, mapFollowupErr(err)
		}
		logx.OrDiscard(s.Logger).Info("api followup cancelled", "id", f.ID, "agent", f.Agent)
		return f, nil
	})
}

func mapFollowupErr(err error) error {
	var ae *Error
	if errors.As(err, &ae) {
		return ae
	}
	switch {
	case errors.Is(err, store.ErrInvalidFollowup), errors.Is(err, followup.ErrInvalidDelay), errors.Is(err, followup.ErrInvalidAt):
		return Errorf(CodeBadRequest, "%s", err.Error())
	case errors.Is(err, store.ErrTooManyFollowups), errors.Is(err, store.ErrFollowupRateLimit):
		return Errorf(CodeBusy, "%s", err.Error())
	case errors.Is(err, store.ErrFollowupNotPending):
		return Errorf(CodeConflict, "%s", err.Error())
	case errors.Is(err, sql.ErrNoRows):
		return Errorf(CodeNotFound, "follow-up not found")
	default:
		return err
	}
}

func (s *Server) handleTeamStatus(w http.ResponseWriter, r *http.Request) {
	if s.TeamStatus == nil {
		writeErr(w, Errorf(CodeUnavailable, "team status unavailable"))
		return
	}
	parent := strings.TrimSpace(r.URL.Query().Get("parent"))
	agent := strings.TrimSpace(r.URL.Query().Get("agent"))
	if strings.Contains(parent, ":") || strings.Contains(agent, ":") {
		writeErr(w, Errorf(CodeBadRequest, "parent and agent must be bare agent names"))
		return
	}
	includeIgnored := r.URL.Query().Get("include_ignored") == "true"
	limit := 10
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > store.MaxRecentAppMessages {
			writeErr(w, Errorf(CodeBadRequest, "limit must be an integer between 1 and %d", store.MaxRecentAppMessages))
			return
		}
		limit = n
	}
	respond(w, func() (any, error) {
		resp, err := s.TeamStatus(r.Context(), parent, agent, includeIgnored, limit)
		if err != nil {
			return nil, err
		}
		if resp.Reports == nil {
			resp.Reports = []ReportStatus{}
		}
		for i := range resp.Reports {
			if len(resp.Reports[i].UnreadMessages) > 0 {
				bounded, trunc := boundMessages(resp.Reports[i].UnreadMessages, maxMessageTextBytes, maxMessagesTotalBytes)
				resp.Reports[i].UnreadMessages = bounded
				if trunc {
					resp.Reports[i].Truncated = true
				}
			}
			if resp.Reports[i].LastMessage != nil && len(resp.Reports[i].LastMessage.Text) > maxMessageTextBytes {
				cp := *resp.Reports[i].LastMessage
				cp.Text = truncateUTF8Bytes(cp.Text, maxMessageTextBytes) + "\n… [truncated]"
				resp.Reports[i].LastMessage = &cp
				resp.Reports[i].Truncated = true
			}
		}
		return resp, nil
	})
}

func (s *Server) handleSendToReport(w http.ResponseWriter, r *http.Request) {
	if s.SendToReport == nil {
		writeErr(w, Errorf(CodeUnavailable, "report messaging unavailable"))
		return
	}
	agent := strings.TrimSpace(r.PathValue("agent"))
	if agent == "" || strings.Contains(agent, ":") {
		writeErr(w, Errorf(CodeBadRequest, "agent must be a bare agent name"))
		return
	}
	var req SendReportRequest
	if !decode(w, r, &req) {
		return
	}
	req.Prompt = strings.TrimSpace(req.Prompt)
	req.From = strings.TrimSpace(req.From)
	if req.Prompt == "" {
		writeErr(w, Errorf(CodeBadRequest, "prompt is required"))
		return
	}
	respond(w, func() (any, error) {
		resp, err := s.SendToReport(r.Context(), agent, req)
		if err != nil {
			return nil, err
		}
		logx.OrDiscard(s.Logger).Info("api send_to_report", "agent", resp.Agent, "parent", resp.Parent, "message_id", resp.MessageID)
		return resp, nil
	})
}

func (s *Server) handleMarkReportRead(w http.ResponseWriter, r *http.Request) {
	if s.MarkReportRead == nil {
		writeErr(w, Errorf(CodeUnavailable, "report read tracking unavailable"))
		return
	}
	agent := strings.TrimSpace(r.PathValue("agent"))
	if agent == "" || strings.Contains(agent, ":") {
		writeErr(w, Errorf(CodeBadRequest, "agent must be a bare agent name"))
		return
	}
	var req MarkReportReadRequest
	if !decode(w, r, &req) {
		return
	}
	if req.ThroughMessageID <= 0 {
		writeErr(w, Errorf(CodeBadRequest, "through_message_id must be a positive message ID"))
		return
	}
	respond(w, func() (any, error) {
		return s.MarkReportRead(r.Context(), agent, req.ThroughMessageID)
	})
}

func (s *Server) handleSetReportIgnored(w http.ResponseWriter, r *http.Request) {
	if s.SetReportIgnored == nil {
		writeErr(w, Errorf(CodeUnavailable, "report preferences unavailable"))
		return
	}
	agent := strings.TrimSpace(r.PathValue("agent"))
	if agent == "" || strings.Contains(agent, ":") {
		writeErr(w, Errorf(CodeBadRequest, "agent must be a bare agent name"))
		return
	}
	var req SetReportIgnoredRequest
	if !decode(w, r, &req) {
		return
	}
	respond(w, func() (any, error) {
		resp, err := s.SetReportIgnored(r.Context(), agent, req.Ignored)
		if err != nil {
			return nil, err
		}
		logx.OrDiscard(s.Logger).Info("api set_report_ignored", "agent", resp.Agent, "parent", resp.Parent, "ignored", resp.Ignored)
		return resp, nil
	})
}
