// Package router runs agent turns for incoming chat messages, one at a time
// per chat, persisting each chat's provider sessions between turns.
package router

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/kyleparisi/ganclaw/internal/agent"
	"github.com/kyleparisi/ganclaw/internal/attachments"
	"github.com/kyleparisi/ganclaw/internal/logx"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// Message is one incoming chat message, with callbacks into its channel.
type Message struct {
	TaskID string
	// RunKind classifies where this turn came from ("app", "telegram",
	// "handoff", "ask", "followup", "job", "review", "run"). Optional.
	RunKind string
	// RunLabel is an optional safe label for live status (e.g. job or session name).
	RunLabel string
	// Provider, if non-empty, pins this turn to that configured provider with no fallback.
	Provider string
	// PreferProvider, if non-empty (and Provider is empty), tries this
	// configured provider first while keeping fallback enabled.
	PreferProvider string
	// Settings overrides any non-zero per-provider fields from the agent's
	// configured Settings for this turn only.
	Settings provider.Settings
	// ReadOnly forces read-only / plan mode and disables MCP servers where supported.
	ReadOnly bool
	// Instructions, if non-empty, replaces the agent's workspace instruction files for this turn.
	Instructions string
	// AppThread marks turns that drive the agent's app-thread working state so the
	// app can deduplicate them against the working AgentRow.
	AppThread bool
	runID     string
	// AppInboxIDs identifies durable app inputs being handed to this turn.
	AppInboxIDs []int64
	// Batch marks ordinary chat messages that may share a turn with queued messages.
	Batch           bool
	warm            bool
	attachmentNotes *string
	// ChatKey identifies the conversation, e.g. "telegram:<bot>:<chat>".
	ChatKey string
	Agent   string
	Text    string
	// Reply sends text back to the chat.
	Reply func(ctx context.Context, text string) error
	// Typing shows a "working" indicator. Optional.
	Typing func(ctx context.Context) error
	// Stream starts a streamed reply for an agent turn. Optional; without
	// it the final text is sent with Reply.
	Stream func(ctx context.Context) *ReplyStream
	// Fetch downloads the message's attachments into dir. Optional. It
	// runs in the chat's worker, so attachments stay in message order.
	Fetch func(ctx context.Context, dir string) ([]provider.Attachment, error)
	// SendFile uploads a file to the chat. Optional; with it, "MEDIA: path"
	// lines in a reply are sent as files instead of shown.
	SendFile func(ctx context.Context, path string) error
	// Ctx, if set, cancels the turn when done (e.g. an API caller gave up).
	Ctx context.Context
	// OnDone, if set, is called once the message has been handled.
	OnDone func(TurnResult)
}

// TurnResult is the outcome of handling one message.
type TurnResult struct {
	TaskID   string
	Provider string // empty for commands and failures
	Text     string // the reply text, or the error message shown
	Err      error
}

// ReplyStream is a reply that is built up while the agent works.
type ReplyStream struct {
	// Append adds streamed text.
	Append func(text string)
	// Reset discards streamed text (a provider failed mid-reply and the
	// next one starts over).
	Reset func()
	// Finish replaces the streamed text with final and flushes it.
	Finish func(ctx context.Context, final string) error
}

// Command is a chat command, for channel menus such as Telegram's.
type Command struct {
	Name        string // without the leading slash
	Description string
}

// Commands lists the commands the router understands.
var Commands = []Command{
	{Name: "new", Description: "Start a new conversation"},
	{Name: "reset", Description: "Clear the conversation (same as /new)"},
	{Name: "stop", Description: "Stop the reply in progress"},
	{Name: "status", Description: "Show model availability and limits"},
	{Name: "waterfall", Description: "Show provider order and cooldowns"},
	{Name: "help", Description: "List commands"},
}

// errStopped is the cancel cause for turns stopped with /stop.
var errStopped = errors.New("stopped by user")

type Config struct {
	Agents map[string]agent.Agent
	Store  *store.Store
	// Run executes a turn, typically (*provider.Chain).Run.
	Run func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error)
	// Warm pre-warms a provider and session before a turn, typically
	// (*provider.Chain).Warm. Optional.
	Warm func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, error)
	// Status reports provider status for /status, typically
	// (*provider.Chain).Status. Optional.
	Status func(ctx context.Context) []provider.Status
	// Waterfall reports the order for a request, typically (*provider.Chain).Waterfall.
	Waterfall func(context.Context, provider.Request) ([]provider.WaterfallEntry, error)
	// DefaultModels are configured provider defaults when an agent has no override.
	DefaultModels map[string]string
	// Now defaults to time.Now; used to format /status.
	Now func() time.Time
	// Transcribe turns an audio attachment into text. Optional; without
	// it audio is passed to the agent as a file only.
	Transcribe func(ctx context.Context, path string) (string, error)
	// OnRunsChanged is notified whenever active runs are added, updated, or finished. Optional.
	OnRunsChanged func([]ActiveRun)

	TurnTimeout    time.Duration // default 35m
	TypingInterval time.Duration // default 4s
	IdleTimeout    time.Duration // idle per-chat worker exits after this; default 5m
	QueueSize      int           // pending messages per chat; default 16
	Logger         *slog.Logger
}

type Router struct {
	cfg Config
	log *slog.Logger
	ctx context.Context

	mu            sync.Mutex
	notifyMu      sync.Mutex
	queues        map[string]chan Message
	active        map[string]context.CancelCauseFunc // running turn per chat
	warming       map[string]bool                    // active pre-warm per chat
	runs          map[string]ActiveRun
	onRunsChanged func([]ActiveRun)
	wg            sync.WaitGroup
}

// WarmRequest asks the router to pre-warm a chat's preferred provider and
// session in the background before the next user message arrives.
type WarmRequest struct {
	ChatKey        string
	Agent          string
	Provider       string
	PreferProvider string
	Settings       provider.Settings
}

// New returns a router whose workers stop when ctx is cancelled.
func New(ctx context.Context, cfg Config) *Router {
	if cfg.TurnTimeout == 0 {
		cfg.TurnTimeout = 35 * time.Minute
	}
	if cfg.TypingInterval == 0 {
		cfg.TypingInterval = 4 * time.Second
	}
	if cfg.IdleTimeout == 0 {
		cfg.IdleTimeout = 5 * time.Minute
	}
	if cfg.QueueSize == 0 {
		cfg.QueueSize = 16
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	return &Router{
		cfg:           cfg,
		log:           logx.OrDiscard(cfg.Logger),
		ctx:           ctx,
		queues:        map[string]chan Message{},
		active:        map[string]context.CancelCauseFunc{},
		warming:       map[string]bool{},
		runs:          map[string]ActiveRun{},
		onRunsChanged: cfg.OnRunsChanged,
	}
}

// Submit queues m for its chat. It returns false if the chat's queue is
// full or the router is shutting down.
func (r *Router) Submit(m Message) bool {
	if r.ctx.Err() != nil {
		return false
	}
	// /stop must not wait behind the turn it is meant to stop.
	if IsStopCommand(m.Text) {
		r.stop(m)
		return true
	}
	r.mu.Lock()
	if r.ctx.Err() != nil {
		r.mu.Unlock()
		return false
	}
	q, ok := r.queues[m.ChatKey]
	if !ok {
		q = make(chan Message, r.cfg.QueueSize)
		r.queues[m.ChatKey] = q
		r.wg.Add(1)
		go r.worker(m.ChatKey, q)
	}
	r.queueRunLocked(&m)
	select {
	case q <- m:
		tracked := m.runID != ""
		r.mu.Unlock()
		if tracked {
			r.notifyRuns()
		}
		return true
	default:
		if m.runID != "" {
			delete(r.runs, m.runID)
		}
		r.mu.Unlock()
		r.log.Warn("chat queue full, dropping message", "chat", m.ChatKey)
		return false
	}
}

// Warm queues a silent, non-blocking pre-warm on w.ChatKey's worker if the
// chat is currently idle and Warm is configured. It returns false only if the
// router is shutting down or the agent is unknown.
func (r *Router) Warm(w WarmRequest) bool {
	if r.ctx.Err() != nil {
		return false
	}
	if _, ok := r.cfg.Agents[w.Agent]; !ok {
		return false
	}
	if r.cfg.Warm == nil {
		return true
	}
	r.mu.Lock()
	if r.ctx.Err() != nil {
		r.mu.Unlock()
		return false
	}
	if r.active[w.ChatKey] != nil || r.warming[w.ChatKey] {
		r.mu.Unlock()
		return true
	}
	q, ok := r.queues[w.ChatKey]
	if ok && len(q) > 0 {
		r.mu.Unlock()
		return true
	}
	if !ok {
		q = make(chan Message, r.cfg.QueueSize)
		r.queues[w.ChatKey] = q
		r.wg.Add(1)
		go r.worker(w.ChatKey, q)
	}
	select {
	case q <- Message{
		ChatKey:        w.ChatKey,
		Agent:          w.Agent,
		Provider:       w.Provider,
		PreferProvider: w.PreferProvider,
		Settings:       w.Settings,
		warm:           true,
	}:
		r.warming[w.ChatKey] = true
		r.mu.Unlock()
		return true
	default:
		r.mu.Unlock()
		return true
	}
}

// Wait blocks until all workers have exited (after ctx is cancelled).
func (r *Router) Wait() { r.wg.Wait() }

func (r *Router) worker(key string, q chan Message) {
	defer r.wg.Done()
	idle := time.NewTimer(r.cfg.IdleTimeout)
	defer idle.Stop()
	for {
		select {
		case m := <-q:
			// Only combine adjacent ordinary chat messages. Commands and API tasks
			// remain ordering barriers and retain their individual callbacks.
			batch := []Message{m}
			if batchable(m) {
				for len(q) > 0 {
					next := <-q
					if !batchable(next) || !sameBatchSettings(m, next) {
						// Keep the barrier and following messages in order.
						r.processBatch(batch)
						batch = []Message{next}
						break
					}
					batch = append(batch, next)
				}
			}
			r.processBatch(batch)
			idle.Reset(r.cfg.IdleTimeout)
		case <-r.ctx.Done():
			r.mu.Lock()
			delete(r.queues, key)
			delete(r.warming, key)
			r.mu.Unlock()
			r.drainQueueRuns(q)
			return
		case <-idle.C:
			// Exit only if nothing arrived; Submit holds mu while sending,
			// so no message can land in q after this check.
			r.mu.Lock()
			if len(q) == 0 {
				delete(r.queues, key)
				r.mu.Unlock()
				return
			}
			r.mu.Unlock()
			idle.Reset(r.cfg.IdleTimeout)
		}
	}
}

// batchable excludes callers with individual cancellation or task outcomes.
func batchable(m Message) bool {
	return m.Batch && !m.warm && m.Ctx == nil && m.TaskID == "" && m.Provider == "" && !m.ReadOnly && m.Instructions == "" && (m.Fetch != nil || command(m.Text) == "")
}

// sameBatchSettings reports whether two queued messages share the same routing
// overrides and may share a turn. Relies on provider.Settings staying comparable.
func sameBatchSettings(a, b Message) bool {
	return a.Agent == b.Agent && a.PreferProvider == b.PreferProvider && a.Settings == b.Settings
}

// processBatch delivers queued chat messages together while preserving each
// message's attachment fetch and completion callback.
func (r *Router) processBatch(batch []Message) {
	if len(batch) == 1 {
		r.process(batch[0])
		return
	}
	m := batch[0]
	var prompts []string
	var absorbed []string
	for i, item := range batch {
		prompts = append(prompts, item.Text)
		if i > 0 {
			m.AppInboxIDs = append(m.AppInboxIDs, item.AppInboxIDs...)
			if item.runID != "" {
				absorbed = append(absorbed, item.runID)
			}
		}
	}
	r.removeRuns(absorbed)
	m.Text = "The following messages arrived in order while you were working. Consider all of them in this turn:\n\n"
	for i, prompt := range prompts {
		m.Text += fmt.Sprintf("Message %d:\n%s\n\n", i+1, prompt)
	}
	var attachmentNotes string
	m.attachmentNotes = &attachmentNotes
	m.Fetch = func(ctx context.Context, dir string) ([]provider.Attachment, error) {
		var all []provider.Attachment
		for i, item := range batch {
			if item.Fetch != nil {
				attachments, err := item.Fetch(ctx, dir)
				if err != nil {
					if ctx.Err() != nil {
						return nil, err
					}
					attachmentNotes += fmt.Sprintf("\nMessage %d attachment could not be retrieved: %s", i+1, truncate(err.Error(), 300))
					continue
				}
				for _, attachment := range attachments {
					attachmentNotes += fmt.Sprintf("\nMessage %d attachment: %s", i+1, attachment.Path)
				}
				all = append(all, attachments...)
			}
		}
		return all, nil
	}
	m.OnDone = func(result TurnResult) {
		for _, item := range batch {
			if item.OnDone != nil {
				item.OnDone(result)
			}
		}
	}
	r.process(m)
}

// stop cancels the chat's running turn, if any.
func (r *Router) stop(m Message) {
	r.mu.Lock()
	cancel := r.active[m.ChatKey]
	r.mu.Unlock()
	if cancel == nil {
		go func() {
			ctx, done := context.WithTimeout(r.ctx, 30*time.Second)
			defer done()
			if err := m.Reply(ctx, "Nothing is running."); err != nil {
				r.log.Error("reply failed", "chat", m.ChatKey, "err", err)
			}
		}()
		return
	}
	r.log.Info("turn stop requested", "chat", m.ChatKey)
	cancel(errStopped)
}

// IsStopCommand reports whether text invokes the immediate stop command.
func IsStopCommand(text string) bool { return command(text) == "stop" }

// command returns the command name if text is a slash command
// ("/status" or "/status@SomeBot"), else "".
func command(text string) string {
	text = strings.TrimSpace(text)
	if !strings.HasPrefix(text, "/") || strings.ContainsAny(text, " \n") {
		return ""
	}
	name, _, _ := strings.Cut(text[1:], "@")
	return strings.ToLower(name)
}

// HelpText describes the commands.
func HelpText() string {
	var b strings.Builder
	b.WriteString("Send a message to talk to the agent. Commands:")
	for _, c := range Commands {
		fmt.Fprintf(&b, "\n/%s — %s", c.Name, c.Description)
	}
	return b.String()
}

func (r *Router) process(m Message) {
	if m.warm {
		r.processWarm(m)
		return
	}
	log := r.log.With("chat", m.ChatKey, "agent", m.Agent)
	tctx, cancelTimeout := context.WithTimeout(r.ctx, r.cfg.TurnTimeout)
	defer cancelTimeout()
	ctx, cancel := context.WithCancelCause(tctx)
	defer cancel(nil)
	if m.Ctx != nil {
		stop := context.AfterFunc(m.Ctx, func() { cancel(context.Cause(m.Ctx)) })
		defer stop()
	}

	var result TurnResult
	if m.OnDone != nil {
		defer func() { m.OnDone(result) }()
	}
	if m.TaskID != "" {
		r.taskUpdate(m.TaskID, "running", "Router started handling task")
		defer func() {
			state, progress := "completed", "Turn and reply delivery completed"
			if result.Err != nil {
				state, progress = "failed", "Turn or reply delivery failed; see destination for details"
			}
			r.taskUpdate(m.TaskID, state, progress)
		}()
	}
	if m.runID != "" {
		r.startRun(m.runID)
		defer r.finishRun(m.runID)
	}

	reply := func(text string) {
		result.Text = text
		// Reply even if the turn timed out, but not after shutdown.
		rctx, rcancel := context.WithTimeout(context.WithoutCancel(r.ctx), 30*time.Second)
		defer rcancel()
		if r.ctx.Err() != nil {
			result.Err = r.ctx.Err()
			return
		}
		if err := m.Reply(rctx, text); err != nil {
			result.Err = err
			log.Error("reply failed", "err", err)
		}
	}

	consumeInbox := func() bool {
		if len(m.AppInboxIDs) == 0 {
			return true
		}
		if err := r.cfg.Store.RemoveAppInboxBatch(ctx, m.AppInboxIDs); err != nil {
			result.Err = err
			log.Error("start queued messages", "err", err)
			reply("Couldn't start the queued messages; they remain pending until the gateway restarts.")
			return false
		}
		return true
	}

	cmd := command(m.Text)
	if m.Fetch != nil {
		cmd = "" // a caption on a file is a message, not a command
	}
	if cmd == "new" || cmd == "reset" || cmd == "help" || cmd == "start" || cmd == "status" || cmd == "waterfall" {
		if !consumeInbox() {
			return
		}
	}
	switch cmd {
	case "new", "reset":
		if err := r.cfg.Store.ResetSessions(ctx, m.ChatKey); err != nil {
			result.Err = err
			log.Error("reset sessions", "err", err)
			reply("Couldn't reset the conversation: " + err.Error())
			return
		}
		log.Info("conversation reset")
		reply("Started a new conversation.")
		return
	case "help", "start":
		reply(HelpText())
		return
	case "waterfall":
		if r.cfg.Waterfall == nil {
			reply("Waterfall status isn't available.")
			return
		}
		a, ok := r.cfg.Agents[m.Agent]
		if !ok {
			reply("This bot isn't connected to an agent.")
			return
		}
		entries, err := r.cfg.Waterfall(ctx, provider.Request{Provider: m.Provider, PreferProvider: m.PreferProvider})
		if err != nil {
			reply("Couldn't read waterfall: " + err.Error())
			return
		}
		settings := a.Settings.WithOverrides(m.Settings)
		var b strings.Builder
		b.WriteString("Waterfall for the next request:\n")
		for i, entry := range entries {
			model := r.cfg.DefaultModels[entry.Provider]
			switch entry.Provider {
			case "codex":
				if settings.CodexModel != "" {
					model = settings.CodexModel
				}
			case "claude":
				if settings.ClaudeModel != "" {
					model = settings.ClaudeModel
				}
			case "antigravity":
				if settings.AntigravityModel != "" {
					model = settings.AntigravityModel
				}
			}
			if model == "" {
				model = "provider default"
			}
			fmt.Fprintf(&b, "%d. %s (%s)", i+1, entry.Provider, model)
			if !entry.CoolingDownUntil.IsZero() {
				fmt.Fprintf(&b, " — cooldown until %s", entry.CoolingDownUntil.UTC().Format("Jan 2 15:04:05 UTC"))
			}
			b.WriteString("\n")
		}
		if m.Provider != "" {
			b.WriteString("Pinned requests try only the selected provider, even during cooldown.")
		} else {
			b.WriteString("Cooldowns can end early if a provider reports recovery; cooled providers are tried if others fail.")
		}
		reply(b.String())
		return
	case "status":
		if r.cfg.Status == nil {
			reply("Status isn't available.")
			return
		}
		reply(provider.FormatStatus(r.cfg.Status(ctx), r.cfg.Now()))
		return
	}

	a, ok := r.cfg.Agents[m.Agent]
	if !ok {
		result.Err = errors.New("task setup failed")
		log.Error("unknown agent")
		reply("This bot isn't connected to an agent.")
		return
	}
	sessions, err := r.cfg.Store.Sessions(ctx, m.ChatKey)
	if err != nil {
		result.Err = errors.New("task setup failed")
		log.Error("load sessions", "err", err)
		reply("Couldn't load the conversation: " + err.Error())
		return
	}
	var instructions string
	if m.Instructions != "" {
		instructions = m.Instructions
	} else {
		instructions, err = a.Instructions()
		if err != nil {
			result.Err = errors.New("task setup failed")
			log.Error("load instructions", "err", err)
			reply("Couldn't load the agent's instructions: " + err.Error())
			return
		}
	}

	r.mu.Lock()
	r.active[m.ChatKey] = cancel
	r.mu.Unlock()
	defer func() {
		r.mu.Lock()
		delete(r.active, m.ChatKey)
		r.mu.Unlock()
	}()

	// Typing covers downloading and transcribing too.
	stopTyping := r.typing(ctx, m)
	defer stopTyping()

	var atts []provider.Attachment
	if m.Fetch != nil {
		if atts, err = m.Fetch(ctx, attachments.Dir(a.Workspace)); err != nil {
			stopTyping()
			result.Err = errors.New("task setup failed")
			log.Warn("fetch attachments", "err", err)
			message := "Couldn't get the attachment: " + truncate(err.Error(), 300)
			if len(m.AppInboxIDs) > 0 {
				message += " The message remains pending until the gateway restarts."
			}
			reply(message)
			return
		}
		log.Info("attachments saved", "count", len(atts))
		r.transcribe(ctx, log, atts)
	}

	if !consumeInbox() {
		return
	}
	if m.attachmentNotes != nil {
		m.Text += *m.attachmentNotes
	}
	if instructions != "" {
		instructions += "\n\n"
	}
	instructions += turnBudgetInstructions(r.cfg.TurnTimeout, m.ReadOnly)
	settings := a.Settings.WithOverrides(m.Settings)
	if m.ReadOnly {
		settings.CodexSandbox = "read-only"
		settings.PermissionMode = "plan"
		settings.AntigravityMode = "plan"
		settings.NoMCP = true
	}

	req := provider.Request{
		Cwd:            a.Workspace,
		Instructions:   instructions,
		Prompt:         BuildPrompt(m.Text, atts),
		Attachments:    atts,
		Settings:       settings,
		Provider:       m.Provider,
		PreferProvider: m.PreferProvider,
	}
	if m.TaskID != "" || m.runID != "" {
		req.OnProgress = progressWriter(func(activity string) {
			if m.TaskID != "" {
				r.taskUpdate(m.TaskID, "running", activity)
			}
			if m.runID != "" {
				r.updateRunProgress(m.runID, activity)
			}
		}, 2*time.Second, r.cfg.Now)
	}
	var stream *ReplyStream
	if m.Stream != nil {
		stream = m.Stream(ctx)
		req.OnDelta = stream.Append
		req.OnReset = stream.Reset
		// Anything already shown is replaced by the final text (or error).
		reply = func(text string) {
			result.Text = text
			rctx, rcancel := context.WithTimeout(context.WithoutCancel(r.ctx), 30*time.Second)
			defer rcancel()
			if r.ctx.Err() != nil {
				result.Err = r.ctx.Err()
				return
			}
			if err := stream.Finish(rctx, text); err != nil {
				result.Err = err
				log.Error("reply failed", "err", err)
			}
		}
	}

	start := time.Now()
	used, res, runErr := r.cfg.Run(ctx, sessions, req)
	stopTyping()

	// Save even on failure: providers may have created sessions.
	sctx, scancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer scancel()
	if err := r.cfg.Store.SaveSessions(sctx, m.ChatKey, sessions); err != nil {
		log.Error("save sessions", "err", err)
	}

	if runErr != nil {
		log.Warn("turn failed", "err", runErr, "duration", time.Since(start))
		reply(r.userError(ctx, m.Provider, runErr))
		result.Err = runErr
		if cause := context.Cause(ctx); cause != nil && !errors.Is(cause, context.Canceled) {
			result.Err = errors.Join(runErr, cause)
		}
		return
	}
	log.Info("turn answered", "provider", used, "reply_len", len(res.Text), "duration", time.Since(start))
	text := res.Text
	var media []string
	if m.SendFile != nil && !m.ReadOnly {
		text, media = ExtractMedia(text)
		if strings.TrimSpace(text) == "" && len(media) > 0 {
			text = "📎"
		}
	}
	if text == "" {
		text = "(no reply)"
	}
	reply(text)
	result.Provider = used
	result.Err = errors.Join(result.Err, r.sendMedia(ctx, log, m, a.Workspace, media))
}

func (r *Router) processWarm(m Message) {
	defer func() {
		r.mu.Lock()
		delete(r.warming, m.ChatKey)
		r.mu.Unlock()
	}()
	if r.cfg.Warm == nil || r.ctx.Err() != nil {
		return
	}
	a, ok := r.cfg.Agents[m.Agent]
	if !ok {
		return
	}

	log := r.log.With("chat", m.ChatKey, "agent", m.Agent)
	ctx, cancel := context.WithTimeout(r.ctx, 20*time.Second)
	defer cancel()

	sessions, err := r.cfg.Store.Sessions(ctx, m.ChatKey)
	if err != nil {
		log.Warn("prewarm load sessions failed", "err", err)
		return
	}
	before := maps.Clone(sessions)
	instructions, err := a.Instructions()
	if err != nil {
		log.Warn("prewarm load instructions failed", "err", err)
		return
	}
	if instructions != "" {
		instructions += "\n\n"
	}
	instructions += turnBudgetInstructions(r.cfg.TurnTimeout, false)
	settings := a.Settings.WithOverrides(m.Settings)

	start := time.Now()
	prov, err := r.cfg.Warm(ctx, sessions, provider.Request{
		Cwd:            a.Workspace,
		Instructions:   instructions,
		Settings:       settings,
		Provider:       m.Provider,
		PreferProvider: m.PreferProvider,
	})
	if !maps.Equal(before, sessions) {
		sctx, scancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
		if serr := r.cfg.Store.SaveSessions(sctx, m.ChatKey, sessions); serr != nil {
			log.Error("save prewarmed sessions", "err", serr)
		}
		scancel()
	}
	if err != nil {
		log.Warn("prewarm failed", "provider", prov, "duration", time.Since(start), "err", err)
		return
	}
	if prov != "" {
		log.Info("session prewarmed", "provider", prov, "duration", time.Since(start))
	}
}

// turnBudgetInstructions guides agents to keep work within the turn timeout.
// It depends only on config, never on per-turn state like the deadline, so
// the instructions stay identical across turns and providers' prompt caches
// keep hitting on resumed conversations.
func turnBudgetInstructions(budget time.Duration, readOnly bool) string {
	text := fmt.Sprintf(`# Long-running work

Each turn is limited to about %s. Break anything that might take a while (builds, test suites, migrations, waiting on CI) into small units of safe, resumable work. Save progress as you go, and if work remains, end with a clear handoff: what's done, what's left, and the next step. Don't claim unfinished work is complete.`, shortDuration(budget))
	if !readOnly {
		text += "\n\nOnce your turn ends, nothing wakes you up unless a follow-up checkback is scheduled. Never say you will monitor CI, builds, deploys, or follow up later unless you actually schedule a checkback before ending your turn."
	}
	return text
}

// shortDuration formats d without trailing zero units: 20m, 1h, 1m30s.
func shortDuration(d time.Duration) string {
	s := d.String()
	if strings.HasSuffix(s, "m0s") {
		s = strings.TrimSuffix(s, "0s")
	}
	if strings.HasSuffix(s, "h0m") {
		s = strings.TrimSuffix(s, "0m")
	}
	return s
}

// sendMedia uploads the files a reply named, resolving relative paths
// against the agent's workspace. Failures are reported in the chat.
func (r *Router) sendMedia(ctx context.Context, log *slog.Logger, m Message, workspace string, paths []string) error {
	var deliveryErr error
	for _, p := range paths {
		if !filepath.IsAbs(p) {
			p = filepath.Join(workspace, p)
		}
		fctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Minute)
		err := m.SendFile(fctx, p)
		cancel()
		if err != nil {
			deliveryErr = errors.Join(deliveryErr, err)
			log.Warn("send file", "path", p, "err", err)
			if rerr := m.Reply(context.WithoutCancel(ctx), "Couldn't send "+filepath.Base(p)+": "+truncate(err.Error(), 300)); rerr != nil {
				log.Error("reply failed", "err", rerr)
			}
			continue
		}
		log.Info("file sent", "path", p)
	}
	return deliveryErr
}

var mediaLineRe = regexp.MustCompile("^\\s*MEDIA:\\s*[`'\"]?(.+?)[`'\"]?\\s*$")

// ExtractMedia removes "MEDIA: path" lines (outside code blocks) from a
// reply and returns the paths they named.
func ExtractMedia(text string) (string, []string) {
	var kept, paths []string
	inCode := false
	for _, line := range strings.Split(text, "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "```") {
			inCode = !inCode
		}
		if m := mediaLineRe.FindStringSubmatch(line); m != nil && !inCode {
			paths = append(paths, m[1])
			continue
		}
		kept = append(kept, line)
	}
	if len(paths) == 0 {
		return text, nil
	}
	return strings.TrimSpace(strings.Join(kept, "\n")), paths
}

// Active reports how many turns are running now.
func (r *Router) Active() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.active)
}

// transcribe fills in transcripts for audio attachments. Failures are
// recorded on the attachment rather than failing the turn.
func (r *Router) transcribe(ctx context.Context, log *slog.Logger, atts []provider.Attachment) {
	if r.cfg.Transcribe == nil {
		return
	}
	for i := range atts {
		if atts[i].Kind != provider.KindAudio {
			continue
		}
		text, err := r.cfg.Transcribe(ctx, atts[i].Path)
		if err != nil {
			log.Warn("transcription failed", "file", atts[i].Name, "err", err)
			atts[i].TranscriptErr = truncate(err.Error(), 200)
			continue
		}
		atts[i].Transcript = text
	}
}

// typing refreshes the typing indicator until the returned func is called.
// Calling stop more than once is fine.
func (r *Router) typing(ctx context.Context, m Message) (stop func()) {
	if m.Typing == nil {
		return func() {}
	}
	tctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer close(done)
		t := time.NewTicker(r.cfg.TypingInterval)
		defer t.Stop()
		for {
			_ = m.Typing(tctx)
			select {
			case <-tctx.Done():
				return
			case <-t.C:
			}
		}
	}()
	var once sync.Once
	return func() { once.Do(func() { cancel(); <-done }) }
}

func (r *Router) userError(ctx context.Context, pinned string, err error) string {
	switch {
	case errors.Is(context.Cause(ctx), errStopped):
		return "Stopped."
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		return fmt.Sprintf("That took longer than %s and was stopped.", r.cfg.TurnTimeout)
	case errors.Is(err, provider.ErrUnavailable):
		if pinned != "" {
			return fmt.Sprintf("Provider %s is unavailable right now. %s", pinned, truncate(err.Error(), 400))
		}
		return "All models are unavailable right now. " + truncate(err.Error(), 400)
	default:
		return "Something went wrong: " + truncate(err.Error(), 400)
	}
}

// BuildPrompt appends a description of saved attachments to the user's text.
func BuildPrompt(text string, atts []provider.Attachment) string {
	if len(atts) == 0 {
		return text
	}
	var b strings.Builder
	if strings.TrimSpace(text) != "" {
		b.WriteString(text)
		b.WriteString("\n\n")
	}
	b.WriteString("The user attached these files (saved in your workspace):")
	for _, a := range atts {
		fmt.Fprintf(&b, "\n- %s: %s (%s", a.Kind, a.Path, a.Name)
		if a.MimeType != "" {
			b.WriteString(", " + a.MimeType)
		}
		fmt.Fprintf(&b, ", %s)", humanSize(a.Size))
		switch {
		case a.Transcript != "":
			fmt.Fprintf(&b, "\n  Transcript: %s", a.Transcript)
		case a.TranscriptErr != "":
			fmt.Fprintf(&b, "\n  (Transcription failed: %s)", a.TranscriptErr)
		}
	}
	return b.String()
}

func humanSize(n int64) string {
	switch {
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.0f KB", float64(n)/(1<<10))
	default:
		return fmt.Sprintf("%d bytes", n)
	}
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}
