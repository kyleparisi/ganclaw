package appchannel

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"

	"github.com/kyleparisi/ganclaw/internal/openitems"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
	"github.com/kyleparisi/ganclaw/internal/tts"
)

// maxJSON caps JSON request bodies.
const maxJSON = 1 << 20

// Handler serves the app API under /app/v1/. Every route except /pair and
// /health needs "Authorization: Bearer <device token>".
func (c *Channel) Handler(version string) http.Handler {
	c.setup()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /app/v1/health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "version": version})
	})
	mux.HandleFunc("POST /app/v1/pair", c.handlePair)

	auth := http.NewServeMux()
	auth.HandleFunc("GET /app/v1/me", c.handleMe)
	auth.HandleFunc("PUT /app/v1/me/push", c.handlePush)
	auth.HandleFunc("DELETE /app/v1/me/push", c.handleDeletePush)
	auth.HandleFunc("DELETE /app/v1/me", c.handleUnpair)
	auth.HandleFunc("GET /app/v1/agents", c.handleAgents)
	auth.HandleFunc("PUT /app/v1/agents/{agent}/parent-ignored", c.handleParentIgnored)
	auth.HandleFunc("GET /app/v1/commands", func(w http.ResponseWriter, r *http.Request) {
		commands := make([]map[string]string, 0, len(router.Commands))
		for _, command := range router.Commands {
			commands = append(commands, map[string]string{"name": command.Name, "description": command.Description})
		}
		writeJSON(w, http.StatusOK, map[string]any{"commands": commands})
	})
	auth.HandleFunc("PUT /app/v1/threads/{agent}/read", c.handleRead)
	auth.HandleFunc("GET /app/v1/threads/{agent}/messages", c.handleMessages)
	auth.HandleFunc("POST /app/v1/threads/{agent}/messages", c.handleSend)
	auth.HandleFunc("POST /app/v1/threads/{agent}/stop", c.handleStop)
	auth.HandleFunc("POST /app/v1/threads/{agent}/reset", c.handleReset)
	auth.HandleFunc("POST /app/v1/threads/{agent}/warm", c.handleWarm)
	auth.HandleFunc("POST /app/v1/threads/{agent}/realtime/start", c.handleRealtimeStart)
	auth.HandleFunc("POST /app/v1/threads/{agent}/realtime/stop", c.handleRealtimeStop)
	auth.HandleFunc("POST /app/v1/threads/{agent}/files", c.handleUpload)
	auth.HandleFunc("GET /app/v1/files/{id}", c.handleFile)
	openitems.RegisterWithHooks(auth, "/app/v1/open-items", c.Store, c.OpenItemHooks)
	auth.HandleFunc("GET /app/v1/runs", c.handleRuns)
	auth.HandleFunc("GET /app/v1/tasks", c.handleTasks)
	auth.HandleFunc("GET /app/v1/tasks/{task}/messages", c.handleTaskMessages)
	auth.HandleFunc("GET /app/v1/jobs", c.handleJobs)
	auth.HandleFunc("GET /app/v1/jobs/{job}/runs", c.handleJobRuns)
	auth.HandleFunc("POST /app/v1/tts", c.handleTTS)
	auth.HandleFunc("GET /app/v1/events", c.handleEvents)
	mux.Handle("/app/v1/", c.requireDevice(auth))
	return mux
}

type ctxKey struct{}

func (c *Channel) requireDevice(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || token == "" {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "missing device token")
			return
		}
		d, found, err := c.Store.AppDeviceByToken(r.Context(), token)
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "failed", err.Error())
			return
		}
		if !found {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "unknown device token; pair this device again")
			return
		}
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), ctxKey{}, d)))
	})
}

// NewPairCode returns a one-time code that pairs a device named name. It is
// called through the local API, i.e. by someone with shell access.
func (c *Channel) NewPairCode(name string) (code string, expires time.Time) {
	c.setup()
	const alphabet = "ABCDEFGHJKMNPQRSTVWXYZ23456789" // no 0/O, 1/I/L, U
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	for i := range b {
		b[i] = alphabet[int(b[i])%len(alphabet)]
	}
	code = string(b[:4]) + "-" + string(b[4:])
	expires = c.Now().Add(c.PairTTL)
	c.mu.Lock()
	defer c.mu.Unlock()
	for k, v := range c.codes {
		if c.Now().After(v.expires) {
			delete(c.codes, k)
		}
	}
	c.codes[code] = pairCode{name: name, expires: expires}
	return code, expires
}

// takeCode consumes a pairing code, returning the device name it was made
// for. Codes are compared in constant time and work once.
func (c *Channel) takeCode(code string) (string, bool) {
	code = strings.ToUpper(strings.TrimSpace(code))
	if len(code) == 8 {
		code = code[:4] + "-" + code[4:]
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for k, v := range c.codes {
		if subtle.ConstantTimeCompare([]byte(k), []byte(code)) == 1 {
			delete(c.codes, k)
			if c.Now().After(v.expires) {
				return "", false
			}
			return v.name, true
		}
	}
	return "", false
}

type pairRequest struct {
	Code       string `json:"code"`
	DeviceName string `json:"device_name,omitempty"`
}

type pairResponse struct {
	Token  string          `json:"token"`
	Device store.AppDevice `json:"device"`
}

func (c *Channel) handlePair(w http.ResponseWriter, r *http.Request) {
	var req pairRequest
	if !decode(w, r, &req) {
		return
	}
	name, ok := c.takeCode(req.Code)
	if !ok {
		// Slow down guessing.
		time.Sleep(300 * time.Millisecond)
		writeErr(w, http.StatusUnauthorized, "bad_code", "that pairing code is wrong or expired; run `ganclaw app pair` for a new one")
		return
	}
	if name == "" {
		name = strings.TrimSpace(req.DeviceName)
	}
	if name == "" {
		name = "phone"
	}
	token := "gca_" + newID(32)
	d := store.AppDevice{ID: newID(8), Name: name, Created: c.Now().UTC()}
	if err := c.Store.AddAppDevice(r.Context(), d.ID, d.Name, token); err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	c.log.Info("device paired", "device", d.Name, "id", d.ID)
	writeJSON(w, http.StatusOK, pairResponse{Token: token, Device: d})
}

// AppCapabilities advertises optional server features to paired devices so
// clients avoid requests for unconfigured capabilities.
type AppCapabilities struct {
	TTS      bool `json:"tts"`
	Realtime bool `json:"realtime"`
}

func (c *Channel) handleMe(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"device": r.Context().Value(ctxKey{}),
		"capabilities": AppCapabilities{
			TTS:      c.TTS != nil || c.TTSStream != nil,
			Realtime: c.realtimeEnabled(),
		},
	})
}

type ttsRequest struct {
	Text string `json:"text"`
}

func (c *Channel) handleTTS(w http.ResponseWriter, r *http.Request) {
	if c.TTSStream == nil && c.TTS == nil {
		writeErr(w, http.StatusNotImplemented, "tts_disabled", "server TTS is not configured")
		return
	}
	var req ttsRequest
	if !decode(w, r, &req) {
		return
	}
	req.Text = strings.TrimSpace(req.Text)
	if req.Text == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "text is required")
		return
	}
	if c.TTSStream != nil {
		stream, err := c.TTSStream(r.Context(), req.Text)
		if err != nil {
			c.writeTTSError(w, r, err)
			return
		}
		if stream.Body == nil {
			c.log.Warn("tts returned empty audio")
			writeErr(w, http.StatusBadGateway, "tts_unavailable", "TTS synthesis failed")
			return
		}
		defer stream.Body.Close()

		ct := stream.ContentType
		if ct == "" {
			ct = "audio/mpeg"
		}
		w.Header().Set("Content-Type", ct)
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.WriteHeader(http.StatusOK)

		flusher, _ := w.(http.Flusher)
		buf := make([]byte, 16<<10)
		for {
			n, readErr := stream.Body.Read(buf)
			if n > 0 {
				if _, writeErr := w.Write(buf[:n]); writeErr != nil {
					return
				}
				if flusher != nil {
					flusher.Flush()
				}
			}
			if readErr != nil {
				if readErr != io.EOF && r.Context().Err() == nil {
					c.log.Warn("tts stream read failed")
					panic(http.ErrAbortHandler)
				}
				return
			}
		}
	}
	audio, err := c.TTS(r.Context(), req.Text)
	if err != nil {
		c.writeTTSError(w, r, err)
		return
	}
	if len(audio.Data) == 0 {
		c.log.Warn("tts returned empty audio")
		writeErr(w, http.StatusBadGateway, "tts_unavailable", "TTS synthesis failed")
		return
	}
	ct := audio.ContentType
	if ct == "" {
		ct = "audio/mpeg"
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Content-Length", strconv.Itoa(len(audio.Data)))
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(audio.Data)
}

func (c *Channel) writeTTSError(w http.ResponseWriter, r *http.Request, err error) {
	if errors.Is(err, context.Canceled) && r.Context().Err() != nil {
		return
	}
	var ttsErr *tts.Error
	if errors.As(err, &ttsErr) {
		switch ttsErr.Kind {
		case tts.ErrBadRequest:
			writeErr(w, http.StatusBadRequest, "bad_request", ttsErr.Message)
		case tts.ErrQuota:
			c.log.Warn("tts quota exceeded")
			writeErr(w, http.StatusTooManyRequests, "tts_quota_exceeded", "TTS quota exceeded")
		case tts.ErrRateLimited:
			c.log.Warn("tts rate limited")
			writeErr(w, http.StatusTooManyRequests, "tts_rate_limited", "TTS rate limited")
		case tts.ErrTimeout:
			c.log.Warn("tts request timed out")
			writeErr(w, http.StatusGatewayTimeout, "tts_timeout", "TTS request timed out")
		case tts.ErrAuth:
			c.log.Error("tts authentication failed")
			writeErr(w, http.StatusBadGateway, "tts_unavailable", "TTS provider authentication failed")
		default:
			c.log.Warn("tts upstream failed", "status", ttsErr.StatusCode)
			writeErr(w, http.StatusBadGateway, "tts_unavailable", "TTS synthesis failed")
		}
		return
	}
	c.log.Warn("tts synthesis failed")
	writeErr(w, http.StatusBadGateway, "tts_unavailable", "TTS synthesis failed")
}

// AgentSummary is one inbox row.
type AgentSummary struct {
	store.AppReadState
	Name          string            `json:"name"`
	Parent        string            `json:"parent,omitempty"`
	ParentIgnored bool              `json:"parent_ignored,omitempty"`
	State         AgentState        `json:"state"`
	Last          *store.AppMessage `json:"last_message,omitempty"`
	// NeedsYou is true when the newest message is asking the user to pick
	// a button.
	NeedsYou bool `json:"needs_you"`
}

func (c *Channel) handleAgents(w http.ResponseWriter, r *http.Request) {
	last, err := c.Store.LastAppMessages(r.Context())
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	reads, err := c.Store.AppReadStates(r.Context())
	if err != nil {
		writeErr(w, 500, "failed", "could not load read positions")
		return
	}
	ignored, err := c.Store.ParentIgnoredAgents(r.Context())
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", "could not load report preferences")
		return
	}
	out := []AgentSummary{}
	for _, n := range c.agentNames() {
		a, ok := c.agent(n)
		if !ok {
			continue
		}
		s := AgentSummary{
			Name:          n,
			Parent:        a.Parent,
			ParentIgnored: a.Parent != "" && ignored[n],
			State:         c.agentState(n),
			AppReadState:  reads[n],
		}
		if m, ok := last[n]; ok {
			s.Last = &m
			s.NeedsYou = len(m.Actions) > 0 && m.Answer == ""
		}
		out = append(out, s)
	}
	writeJSON(w, http.StatusOK, map[string]any{"agents": out})
}

func (c *Channel) handleParentIgnored(w http.ResponseWriter, r *http.Request) {
	n, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	a, _ := c.agent(n)
	parent := a.Parent
	if parent == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("agent %q has no parent", n))
		return
	}
	var req struct {
		Ignored bool `json:"ignored"`
	}
	if !decode(w, r, &req) {
		return
	}
	if err := c.Store.SetParentIgnored(r.Context(), n, req.Ignored); err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", "could not save report preference")
		return
	}
	c.PublishParentIgnored(n, req.Ignored)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":             true,
		"agent":          n,
		"parent":         parent,
		"parent_ignored": req.Ignored,
	})
}

func (c *Channel) agentParam(w http.ResponseWriter, r *http.Request) (string, bool) {
	n := r.PathValue("agent")
	if _, ok := c.agent(n); !ok {
		writeErr(w, http.StatusNotFound, "unknown_agent", fmt.Sprintf("no agent named %q", n))
		return "", false
	}
	return n, true
}

func (c *Channel) handleMessages(w http.ResponseWriter, r *http.Request) {
	n, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	before, _ := strconv.ParseInt(r.URL.Query().Get("before"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	msgs, err := c.Store.AppMessages(r.Context(), n, before, limit)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	if msgs == nil {
		msgs = []store.AppMessage{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"messages": msgs, "state": c.agentState(n)})
}

type sendRequest struct {
	Text    string   `json:"text"`
	FileIDs []string `json:"file_ids,omitempty"`
	// ReplyTo is the message this answers, e.g. the one whose button was
	// tapped.
	ReplyTo int64 `json:"reply_to,omitempty"`
	// Voice marks a message spoken in drive mode: the agent is asked for a
	// short answer that reads well aloud. The stored text is unchanged.
	Voice bool `json:"voice,omitempty"`
	// DriveMode is independent of the short-answer preference.
	DriveMode bool `json:"drive_mode,omitempty"`
}

// VoicePrefix is added to the prompt of drive-mode messages.
const VoicePrefix = "[The user is driving and will hear your reply read aloud. Answer in one or two short spoken sentences, with no Markdown, code or lists. If there are details, say they are in the thread and put them after a line containing only ---.]\n\n"

// DriveWorkPrefix keeps the conversational turn free while a separate
// session performs work. The explicit destination lets results return to
// the same app thread without relying on Telegram contact defaults.
const DriveWorkPrefix = "[Drive mode: keep this conversation responsive. Handle simple conversation and quick questions directly in this turn, including quick read-only lookups that only need one or two fast tool calls (such as checking a file, git or CI status, open items, or a quick search). For heavier or multi-step work—such as code changes, deep research, builds, browser automation, or anything likely to take more than ~15 seconds—delegate it to a background agent instead of doing it in this conversational turn. Use ganclaw hand_off with agent %q, to %q, and a unique nonempty session for that task. Pass fast=true on hand_off (or ask_agent) for lightweight lookups, status checks, or simple tasks; omit fast for coding, deep research, or complex work. Include all necessary context and tell the worker to do the work directly without delegating it again, and to start its reply with one or two short spoken sentences summarising the result, then a line containing only ---, then any details. After the handoff confirms it is queued, briefly acknowledge and end this turn immediately; do not wait or poll for completion. The worker's result is read aloud to the user when it arrives. Retain the task_id returned by hand_off. For status questions, use task_status by ID, or discover recent tasks if the ID is unavailable. Queued means waiting; report running only when task_status says running. Progress is the latest observed activity, not continuous live visibility. Never claim work has been queued until the handoff succeeds; if delegation is unavailable or fails, say so.]\n\n"

func (c *Channel) handleSend(w http.ResponseWriter, r *http.Request) {
	n, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	var req sendRequest
	if !decode(w, r, &req) {
		return
	}
	req.Text = strings.TrimSpace(req.Text)
	if req.Text == "" && len(req.FileIDs) == 0 {
		writeErr(w, http.StatusBadRequest, "bad_request", "text or file_ids is required")
		return
	}
	ctx := r.Context()
	var files []store.AppFile
	for _, id := range req.FileIDs {
		f, found, err := c.Store.AppFile(ctx, id)
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "failed", err.Error())
			return
		}
		if !found || f.Thread != n {
			writeErr(w, http.StatusBadRequest, "bad_request", fmt.Sprintf("no file %q in this thread", id))
			return
		}
		files = append(files, f)
	}

	driveMode := req.Voice || req.DriveMode
	prompt := req.Text
	if !isBareSlashCommand(req.Text) && c.TeamPulse != nil {
		if pulse := strings.TrimSpace(c.TeamPulse(ctx, n)); pulse != "" {
			prompt = pulse + "\n\n" + prompt
		}
	}
	if driveMode {
		prompt = fmt.Sprintf(DriveWorkPrefix, n, "app:"+n) + prompt
	}
	if req.Voice {
		prompt = VoicePrefix + prompt
	}
	if req.ReplyTo != 0 {
		orig, err := c.Store.AppMessage(ctx, req.ReplyTo)
		if err != nil || orig.Thread != n {
			writeErr(w, http.StatusBadRequest, "bad_request", "reply_to is not a message in this thread")
			return
		}
		prompt = withReply(orig, prompt)
		if orig.Answer == "" && containsFold(orig.Actions, req.Text) {
			orig.Answer = req.Text
			if updated, err := c.Store.UpdateAppMessage(ctx, orig); err == nil {
				c.publishMessage(updated)
			}
		}
	}

	isStop := router.IsStopCommand(prompt)
	if !isStop {
		c.sendMu.Lock()
		defer c.sendMu.Unlock()
	}
	var fileIDs []string
	for _, f := range files {
		fileIDs = append(fileIDs, f.ID)
	}
	message := store.AppMessage{Thread: n, Role: store.RoleUser, Text: req.Text, Files: files, ReplyTo: req.ReplyTo}
	var m store.AppMessage
	var err error
	if isStop {
		m, err = c.Store.AddAppMessage(ctx, message)
	} else {
		m, err = c.Store.AddAppInboxMessage(ctx, message, prompt, fileIDs, driveMode)
	}
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	c.publishMessage(m)

	msg := c.Message(n, prompt, "")
	msg.Batch = true
	if !isStop {
		c.setDriveMode(n, driveMode)
		if driveMode {
			c.applyDriveSettings(n, &msg)
		}
	}
	if !isStop {
		msg.AppInboxIDs = []int64{m.ID}
	}
	if len(files) > 0 {
		msg.Fetch = c.fetcher(files)
	}
	// Set before submitting: a fast turn's OnDone must win over this.
	prev := c.agentState(n)
	// /stop is handled immediately and has no queued turn or OnDone.
	// Marking an idle agent queued here would leave it working forever.
	if !prev.Working && !isStop {
		c.setState(n, AgentState{Working: true, Detail: "Queued", Since: c.Now()})
	}
	if !c.Submit(msg) {
		if !isStop {
			if err := c.Store.RemoveAppInbox(context.WithoutCancel(ctx), m.ID); err != nil {
				c.log.Error("remove rejected inbox message", "err", err)
				writeErr(w, http.StatusInternalServerError, "failed", "could not reject the queued message")
				return
			}
		}
		c.setState(n, prev)
		_, _ = c.Post(context.WithoutCancel(ctx), n, store.RoleSystem, "I'm busy with earlier messages — please try again in a bit.", "")
		writeErr(w, http.StatusTooManyRequests, "busy", "that thread has too many queued messages")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"message": m})
}

// maxReplyContext caps how much of a replied-to message is quoted.
const maxReplyContext = 2000

// withReply tells the agent which message the user is answering. The quote
// matches the Telegram channel's format; the reference line after it is
// app-only, since app messages have stable IDs the agent can refer back to.
func withReply(orig store.AppMessage, text string) string {
	who := "your earlier message"
	switch orig.Role {
	case store.RoleUser:
		who = "the user's earlier message"
	case store.RoleSystem:
		who = "an earlier system notice"
	}
	quoted := orig.Text
	if quoted == "" {
		quoted = "(a message without text)"
		if len(orig.Files) > 0 {
			names := make([]string, 0, len(orig.Files))
			for _, f := range orig.Files {
				names = append(names, fmt.Sprintf("%q", f.Name))
			}
			quoted = "(attachments: " + strings.Join(names, ", ") + ")"
		}
	}
	if runes := []rune(quoted); len(runes) > maxReplyContext {
		quoted = string(runes[:maxReplyContext]) + " …"
	}
	return "[Replying to " + who + ":]\n> " + strings.ReplaceAll(quoted, "\n", "\n> ") +
		fmt.Sprintf("\n[App message reference: thread=%q, id=%d]\n\n", orig.Thread, orig.ID) + text
}

func containsFold(list []string, s string) bool {
	for _, v := range list {
		if strings.EqualFold(v, s) {
			return true
		}
	}
	return false
}

func isBareSlashCommand(text string) bool {
	t := strings.TrimSpace(text)
	return strings.HasPrefix(t, "/") && !strings.ContainsAny(t, " \n")
}

// Sentinel errors returned by SendFromParent.
var (
	ErrUnknownAgent   = errors.New("unknown agent")
	ErrInvalidReplyTo = errors.New("reply_to is not a message in this thread")
	ErrQueueFull      = errors.New("that thread has too many queued messages")
)

// ParentSendRequest dispatches a directive from a parent/COO agent into a
// direct report's main app conversation.
type ParentSendRequest struct {
	Agent        string
	Parent       string
	Text         string
	ReplyTo      int64
	NotifyParent bool
	// OnReply runs asynchronously once the report's turn finishes, overriding
	// Channel.OnParentReply for this request when set.
	OnReply func(reply *store.AppMessage, res router.TurnResult)
}

// SendFromParent posts a directive from a parent/COO agent directly into a
// report's main app thread and queues its turn in that thread's conversation.
func (c *Channel) SendFromParent(ctx context.Context, req ParentSendRequest) (store.AppMessage, error) {
	c.setup()
	if _, ok := c.agent(req.Agent); !ok {
		return store.AppMessage{}, fmt.Errorf("%w: %q", ErrUnknownAgent, req.Agent)
	}
	text := strings.TrimSpace(req.Text)
	if text == "" {
		return store.AppMessage{}, errors.New("prompt is required")
	}
	prompt := fmt.Sprintf("[Instruction from %s on behalf of the user:]\n\n%s", req.Parent, text)
	if req.ReplyTo != 0 {
		orig, err := c.Store.AppMessage(ctx, req.ReplyTo)
		if err != nil || orig.Thread != req.Agent {
			return store.AppMessage{}, ErrInvalidReplyTo
		}
		prompt = withReply(orig, prompt)
		if orig.Answer == "" && containsFold(orig.Actions, text) {
			orig.Answer = text
			if updated, err := c.Store.UpdateAppMessage(ctx, orig); err == nil {
				c.publishMessage(updated)
			}
		}
	}

	c.sendMu.Lock()
	defer c.sendMu.Unlock()

	notifyParent := ""
	if req.NotifyParent {
		notifyParent = req.Parent
	}
	storedText := fmt.Sprintf("[Via %s] %s", req.Parent, text)
	message := store.AppMessage{Thread: req.Agent, Role: store.RoleUser, Text: storedText, ReplyTo: req.ReplyTo}
	m, err := c.Store.AddAppInboxParentMessage(ctx, message, prompt, notifyParent)
	if err != nil {
		return store.AppMessage{}, err
	}
	c.publishMessage(m)

	msg, t := c.messageTurn(req.Agent, prompt, "")
	msg.AppInboxIDs = []int64{m.ID}
	baseDone := msg.OnDone
	msg.OnDone = func(res router.TurnResult) {
		if baseDone != nil {
			baseDone(res)
		}
		reply := t.finalMessage()
		if req.OnReply != nil {
			go req.OnReply(reply, res)
		} else if notifyParent != "" && c.OnParentReply != nil {
			go c.OnParentReply(notifyParent, req.Agent, reply, res)
		}
	}
	prev := c.agentState(req.Agent)
	if !prev.Working {
		c.setState(req.Agent, AgentState{Working: true, Detail: "Queued", Since: c.Now()})
	}
	if !c.Submit(msg) {
		if err := c.Store.RemoveAppInbox(context.WithoutCancel(ctx), m.ID); err != nil {
			c.log.Error("remove rejected parent inbox message", "err", err)
			return store.AppMessage{}, fmt.Errorf("could not reject the queued message: %w", err)
		}
		c.setState(req.Agent, prev)
		return store.AppMessage{}, ErrQueueFull
	}
	return m, nil
}

// handleStop and handleReset reuse the router's /stop and /new commands.
func (c *Channel) handleStop(w http.ResponseWriter, r *http.Request) {
	c.command(w, r, "/stop")
}

func (c *Channel) handleReset(w http.ResponseWriter, r *http.Request) {
	c.command(w, r, "/new")
}

type warmRequest struct {
	DriveMode bool `json:"drive_mode,omitempty"`
}

func (c *Channel) handleWarm(w http.ResponseWriter, r *http.Request) {
	n, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	var req warmRequest
	if r.Body != nil {
		dec := json.NewDecoder(io.LimitReader(r.Body, maxJSON))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeErr(w, http.StatusBadRequest, "bad_request", "invalid JSON: "+err.Error())
			return
		}
	}
	if c.Warm != nil {
		warm := router.WarmRequest{
			ChatKey: ChatKey(n),
			Agent:   n,
		}
		if req.DriveMode {
			a, _ := c.agent(n)
			warm.PreferProvider = a.Drive.Provider
			warm.Settings = a.Drive.Settings
		}
		c.Warm(warm)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (c *Channel) command(w http.ResponseWriter, r *http.Request, cmd string) {
	n, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	m := c.Message(n, cmd, "")
	t := &turn{c: c, agent: n}
	m.Reply = func(ctx context.Context, text string) error {
		_, err := t.c.Post(ctx, n, store.RoleSystem, text, "")
		return err
	}
	m.Stream, m.Typing, m.OnDone = nil, nil, nil
	if !c.Submit(m) {
		writeErr(w, http.StatusTooManyRequests, "busy", "that thread has too many queued messages")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleUpload stores the raw request body as a file in the thread. The
// name comes from ?name= (or X-Filename) and the type from Content-Type.
func (c *Channel) handleUpload(w http.ResponseWriter, r *http.Request) {
	n, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	name := r.URL.Query().Get("name")
	if name == "" {
		name = r.Header.Get("X-Filename")
	}
	if name == "" {
		name = "file"
	}
	r.Body = http.MaxBytesReader(w, r.Body, MaxFileSize+1)
	f, err := c.saveFile(r.Context(), n, name, r.Header.Get("Content-Type"), r.Body)
	if err != nil {
		var mbe *http.MaxBytesError
		if errors.As(err, &mbe) || strings.Contains(err.Error(), "too large") {
			writeErr(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("files are limited to %d MB", MaxFileSize>>20))
			return
		}
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"file": f})
}

func (c *Channel) handleFile(w http.ResponseWriter, r *http.Request) {
	f, found, err := c.Store.AppFile(r.Context(), r.PathValue("id"))
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	if !found {
		writeErr(w, http.StatusNotFound, "not_found", "no such file")
		return
	}
	fh, err := os.Open(f.Path)
	if err != nil {
		writeErr(w, http.StatusGone, "gone", "the file is no longer stored")
		return
	}
	defer fh.Close()
	st, err := fh.Stat()
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	w.Header().Set("Content-Type", f.Mime)
	w.Header().Set("Content-Disposition", fmt.Sprintf("inline; filename=%q", f.Name))
	w.Header().Set("X-Content-Type-Options", "nosniff")
	http.ServeContent(w, r, "", st.ModTime(), fh)
}

// JobSummary is a scheduled job as the app sees it: the runs it posted.
type JobSummary struct {
	Name    string           `json:"name"`
	Agent   string           `json:"agent"`
	LastRun store.AppMessage `json:"last_run"`
	Runs    int              `json:"runs"`
	// Problems counts recent runs that failed or asked for attention.
	Problems int `json:"problems"`
}

// backgroundJob tags work handed off to its own session
// (agenttools.BackgroundJob); drive mode reads those results aloud.
const backgroundJob = store.BackgroundJob

func (c *Channel) handleJobs(w http.ResponseWriter, r *http.Request) {
	runs, err := c.Store.AppJobRuns(r.Context(), "", 500)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	byName := map[string]*JobSummary{}
	out := []*JobSummary{}
	for _, m := range runs { // newest first
		if m.Job == backgroundJob {
			continue // listed under Tasks; the job name only marks drive-mode results
		}
		j, ok := byName[m.Job]
		if !ok {
			j = &JobSummary{Name: m.Job, Agent: m.Thread, LastRun: m}
			byName[m.Job] = j
			out = append(out, j)
		}
		j.Runs++
		if m.Status == store.StatusError || (len(m.Actions) > 0 && m.Answer == "") {
			j.Problems++
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"jobs": out})
}

func (c *Channel) handleJobRuns(w http.ResponseWriter, r *http.Request) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	runs, err := c.Store.AppJobRuns(r.Context(), r.PathValue("job"), limit)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	if runs == nil {
		runs = []store.AppMessage{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"runs": runs})
}

// handleEvents streams Events over a WebSocket. It starts with one "agent"
// event per working agent so the client's state is complete.
func (c *Channel) handleEvents(w http.ResponseWriter, r *http.Request) {
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return // Accept has written the error
	}
	defer conn.CloseNow()
	sub := c.hub.subscribe()
	defer c.hub.unsubscribe(sub)
	ctx := conn.CloseRead(r.Context())

	send := func(e Event) error {
		data, err := json.Marshal(e)
		if err != nil {
			return err
		}
		wctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		return conn.Write(wctx, websocket.MessageText, data)
	}
	if err := send(Event{Type: "hello"}); err != nil {
		return
	}
	for _, n := range c.agentNames() {
		if s := c.agentState(n); s.Working {
			if err := send(Event{Type: "agent", Agent: n, State: &s}); err != nil {
				return
			}
		}
	}
	if c.ActiveRuns != nil {
		runs := c.ActiveRuns()
		if runs == nil {
			runs = []router.ActiveRun{}
		}
		if err := send(Event{Type: "runs", Runs: &runs}); err != nil {
			return
		}
	}
	ping := time.NewTicker(30 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-sub.closed:
			conn.Close(websocket.StatusTryAgainLater, "fell behind; reconnect")
			return
		case e := <-sub.ch:
			if err := send(e); err != nil {
				return
			}
		case <-ping.C:
			pctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			err := conn.Ping(pctx)
			cancel()
			if err != nil {
				return
			}
		}
	}
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	dec := json.NewDecoder(io.LimitReader(r.Body, maxJSON))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "invalid JSON: "+err.Error())
		return false
	}
	return true
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]any{"ok": false, "error": map[string]string{"code": code, "message": msg}})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
