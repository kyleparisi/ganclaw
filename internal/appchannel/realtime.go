package appchannel

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/provider/codex"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// RealtimeBackend connects the app channel's WebRTC signaling routes to a
// provider capable of Codex realtime v3 sessions.
type RealtimeBackend struct {
	Start        func(context.Context, codex.RealtimeStartRequest) (codex.RealtimeStartResult, error)
	Stop         func(ctx context.Context, threadID, sessionID string) error
	DefaultVoice string
}

// RealtimeEvent is carried inside Event{Type: "realtime"} over /app/v1/events.
type RealtimeEvent struct {
	Kind      string `json:"kind"` // transcript_delta | transcript_done | error | closed
	SessionID string `json:"session_id,omitempty"`
	Role      string `json:"role,omitempty"`    // user | assistant
	Delta     string `json:"delta,omitempty"`   // transcript_delta
	Text      string `json:"text,omitempty"`    // transcript_done
	Message   string `json:"message,omitempty"` // error
	Reason    string `json:"reason,omitempty"`  // closed
}

type activeRealtime struct {
	seq       uint64
	threadID  string
	sessionID string
	closed    bool
}

type realtimeStartRequest struct {
	SDP          string `json:"sdp"`
	Voice        string `json:"voice,omitempty"`
	ShortAnswers bool   `json:"short_answers,omitempty"`
}

type realtimeStartResponse struct {
	SessionID string `json:"session_id"`
	SDP       string `json:"sdp"`
	Voice     string `json:"voice,omitempty"`
}

type realtimeStopRequest struct {
	SessionID string `json:"session_id,omitempty"`
}

const shortVoiceInstructions = "Keep spoken replies concise, natural, and conversational — 1 to 3 short sentences unless the user asks for full detail. When delegating tool or computer-use work, briefly acknowledge what you're doing and report the result clearly once finished."

func (c *Channel) realtimeEnabled() bool {
	return c.Realtime != nil && c.Realtime.Start != nil && c.Realtime.Stop != nil
}

func (c *Channel) realtimeStartLock(agentName string) *sync.Mutex {
	c.mu.Lock()
	defer c.mu.Unlock()
	m := c.realtimeLocks[agentName]
	if m == nil {
		m = &sync.Mutex{}
		c.realtimeLocks[agentName] = m
	}
	return m
}

func (c *Channel) handleRealtimeStart(w http.ResponseWriter, r *http.Request) {
	if !c.realtimeEnabled() {
		writeErr(w, http.StatusNotImplemented, "realtime_disabled", "live WebRTC voice is not enabled on this server")
		return
	}
	agentName, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	a, ok := c.agent(agentName)
	if !ok {
		writeErr(w, http.StatusNotFound, "unknown_agent", "unknown agent "+agentName)
		return
	}

	var req realtimeStartRequest
	if !decode(w, r, &req) {
		return
	}
	req.SDP = strings.TrimSpace(req.SDP)
	if req.SDP == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "sdp offer is required")
		return
	}

	// Serialize realtime starts per agent so concurrent starts never create
	// duplicate Codex threads or let an older Start call stop a newer session.
	startMu := c.realtimeStartLock(agentName)
	startMu.Lock()
	defer startMu.Unlock()

	chatKey := ChatKey(agentName)
	sessions, err := c.Store.Sessions(r.Context(), chatKey)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "failed", err.Error())
		return
	}
	if sessions == nil {
		sessions = provider.Sessions{}
	}

	instructions, err := a.Instructions()
	if err != nil {
		c.log.Warn("load agent instructions for realtime", "agent", agentName, "err", err)
	}
	if c.TeamPulse != nil {
		if pulse := strings.TrimSpace(c.TeamPulse(r.Context(), agentName)); pulse != "" {
			if instructions != "" {
				instructions += "\n\n" + pulse
			} else {
				instructions = pulse
			}
		}
	}

	voice := strings.TrimSpace(req.Voice)
	if voice == "" {
		voice = strings.TrimSpace(c.Realtime.DefaultVoice)
	}
	var startInstructions string
	if req.ShortAnswers {
		startInstructions = shortVoiceInstructions
	}

	settings := a.Settings
	if a.Drive.Settings.CodexModel != "" {
		settings.CodexModel = a.Drive.Settings.CodexModel
	}

	// Allocate and reserve a unique monotonic session ID before Start so
	// concurrent starts or early closed events never leave stale entries behind.
	c.mu.Lock()
	c.realtimeSeq++
	seq := c.realtimeSeq
	sessionID := fmt.Sprintf("rt-%d", seq)
	c.realtimeSessions[agentName] = activeRealtime{
		seq:       seq,
		sessionID: sessionID,
	}
	c.mu.Unlock()

	startCtx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()

	res, err := c.Realtime.Start(startCtx, codex.RealtimeStartRequest{
		Thread: provider.Request{
			Cwd:          a.Workspace,
			Instructions: instructions,
			Session:      sessions["codex"],
			Settings:     settings,
		},
		ClientSessionID:   sessionID,
		SDP:               req.SDP,
		Voice:             voice,
		StartInstructions: startInstructions,
		OnEvent: func(ev codex.RealtimeEvent) {
			ev.SessionID = sessionID
			c.handleRealtimeEvent(agentName, ev)
		},
	})
	if err != nil {
		c.mu.Lock()
		if cur, exists := c.realtimeSessions[agentName]; exists && cur.sessionID == sessionID {
			delete(c.realtimeSessions, agentName)
		}
		c.mu.Unlock()
		status := http.StatusBadGateway
		code := "realtime_failed"
		if errors.Is(err, provider.ErrUnavailable) {
			status = http.StatusServiceUnavailable
			code = "realtime_unavailable"
		}
		writeErr(w, status, code, err.Error())
		return
	}

	if res.ThreadID != "" && res.ThreadID != sessions["codex"] {
		sessions["codex"] = res.ThreadID
		saveCtx, saveCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer saveCancel()
		if err := c.Store.SaveSessions(saveCtx, chatKey, sessions); err != nil {
			c.log.Warn("save codex session after realtime start", "agent", agentName, "err", err)
		}
	}

	// Only record threadID if this session is still the latest and not already closed.
	var superseded bool
	c.mu.Lock()
	if cur, exists := c.realtimeSessions[agentName]; exists && cur.sessionID == sessionID && !cur.closed {
		cur.threadID = res.ThreadID
		c.realtimeSessions[agentName] = cur
	} else {
		superseded = true
	}
	c.mu.Unlock()

	if superseded {
		_ = c.Realtime.Stop(context.Background(), res.ThreadID, sessionID)
		writeErr(w, http.StatusConflict, "realtime_superseded", "a newer voice session replaced this one")
		return
	}

	writeJSON(w, http.StatusOK, realtimeStartResponse{
		SessionID: sessionID,
		SDP:       res.SDP,
		Voice:     res.Voice,
	})
}

func (c *Channel) handleRealtimeStop(w http.ResponseWriter, r *http.Request) {
	if !c.realtimeEnabled() {
		writeErr(w, http.StatusNotImplemented, "realtime_disabled", "live WebRTC voice is not enabled on this server")
		return
	}
	agentName, ok := c.agentParam(w, r)
	if !ok {
		return
	}
	var req realtimeStopRequest
	if r.Body != nil {
		dec := json.NewDecoder(io.LimitReader(r.Body, maxJSON))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeErr(w, http.StatusBadRequest, "bad_request", "invalid JSON: "+err.Error())
			return
		}
	}

	c.mu.Lock()
	active, exists := c.realtimeSessions[agentName]
	if exists && (req.SessionID == "" || active.sessionID == req.SessionID) {
		active.closed = true
		delete(c.realtimeSessions, agentName)
	} else {
		exists = false
	}
	c.mu.Unlock()

	if exists && active.threadID != "" {
		if err := c.Realtime.Stop(context.Background(), active.threadID, active.sessionID); err != nil {
			c.log.Warn("stop realtime session", "agent", agentName, "err", err)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (c *Channel) handleRealtimeEvent(agentName string, ev codex.RealtimeEvent) {
	if ev.Kind == codex.RealtimeClosed {
		c.mu.Lock()
		if active, ok := c.realtimeSessions[agentName]; ok && active.sessionID == ev.SessionID {
			delete(c.realtimeSessions, agentName)
		}
		c.mu.Unlock()
	}

	c.hub.publish(Event{
		Type:   "realtime",
		Thread: agentName,
		Realtime: &RealtimeEvent{
			Kind:      string(ev.Kind),
			SessionID: ev.SessionID,
			Role:      ev.Role,
			Delta:     ev.Delta,
			Text:      ev.Text,
			Message:   ev.Message,
			Reason:    ev.Reason,
		},
	})

	// Persist completed voice transcripts quietly (no APNs push for spoken replies).
	if ev.Kind == codex.RealtimeTranscriptDone && strings.TrimSpace(ev.Text) != "" {
		var role string
		switch strings.ToLower(strings.TrimSpace(ev.Role)) {
		case "user":
			role = store.RoleUser
		case "assistant", "agent":
			role = store.RoleAgent
		}
		if role != "" {
			postCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if _, err := c.PostMessage(postCtx, store.AppMessage{
				Thread: agentName,
				Role:   role,
				Text:   strings.TrimSpace(ev.Text),
				Quiet:  true,
			}); err != nil {
				c.log.Warn("persist realtime transcript", "agent", agentName, "role", role, "err", err)
			}
		}
	}
}
