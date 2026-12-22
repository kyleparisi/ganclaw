package codex

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/kyleparisi/ganclaw/internal/provider"
)

// RealtimeEventKind classifies asynchronous events emitted by an active Codex
// realtime voice session.
type RealtimeEventKind string

const (
	RealtimeTranscriptDelta RealtimeEventKind = "transcript_delta"
	RealtimeTranscriptDone  RealtimeEventKind = "transcript_done"
	RealtimeError           RealtimeEventKind = "error"
	RealtimeClosed          RealtimeEventKind = "closed"
)

// RealtimeEvent is delivered to the session's OnEvent callback in order.
type RealtimeEvent struct {
	Kind      RealtimeEventKind
	ThreadID  string
	SessionID string
	Role      string // "user" | "assistant"
	Delta     string // transcript_delta
	Text      string // transcript_done
	Message   string // error
	Reason    string // closed
}

// RealtimeStartRequest negotiates a WebRTC v3 voice session on a Codex thread.
type RealtimeStartRequest struct {
	Thread            provider.Request
	ClientSessionID   string
	SDP               string
	Voice             string
	StartInstructions string
	OnEvent           func(RealtimeEvent)
}

// RealtimeStartResult returns the negotiated SDP answer and Codex thread ID.
type RealtimeStartResult struct {
	ThreadID  string
	SessionID string
	SDP       string
	Voice     string
}

type realtimeSession struct {
	threadID        string
	clientSessionID string
	srv             *server
	onEvent         func(RealtimeEvent)

	mu        sync.Mutex
	sessionID string
	started   bool
	closed    bool

	sdpCh    chan string
	errCh    chan string
	closedCh chan string
	stopAck  chan struct{}
	ackOnce  sync.Once
	done     chan struct{}
	events   chan RealtimeEvent

	releaseOnce sync.Once
	releaseFn   func()
}

func (rt *realtimeSession) release() {
	rt.releaseOnce.Do(func() {
		if rt.releaseFn != nil {
			rt.releaseFn()
		}
	})
}

func (rt *realtimeSession) ackClosed() {
	rt.ackOnce.Do(func() { close(rt.stopAck) })
}

func (rt *realtimeSession) emit(ev RealtimeEvent) {
	if rt.onEvent == nil {
		return
	}
	select {
	case rt.events <- ev:
	default:
		// Drop delta if subscriber falls behind rather than blocking RPC reads.
		if ev.Kind != RealtimeTranscriptDelta {
			select {
			case <-rt.events:
			default:
			}
			select {
			case rt.events <- ev:
			default:
			}
		}
	}
}

func (rt *realtimeSession) markClosed(reason string) {
	rt.mu.Lock()
	if rt.closed {
		rt.mu.Unlock()
		return
	}
	rt.closed = true
	rt.mu.Unlock()
	select {
	case rt.closedCh <- reason:
	default:
	}
}

func (rt *realtimeSession) effectiveSessionID() string {
	if rt.clientSessionID != "" {
		return rt.clientSessionID
	}
	rt.mu.Lock()
	defer rt.mu.Unlock()
	if rt.sessionID != "" {
		return rt.sessionID
	}
	return rt.threadID
}

// StartRealtime starts or resumes the agent's Codex thread and negotiates a
// WebRTC v3 realtime voice session using the client's SDP offer.
//
// While the session is active, Provider holds a shared read lock on p.gate so
// idle/maintenance restarts never interrupt a live voice call.
func (p *Provider) StartRealtime(ctx context.Context, req RealtimeStartRequest) (RealtimeStartResult, error) {
	if !p.cfg.EnableExperimentalAPI {
		return RealtimeStartResult{}, errors.New("codex realtime is disabled on this server")
	}
	if strings.TrimSpace(req.SDP) == "" {
		return RealtimeStartResult{}, errors.New("realtime start: SDP offer is required")
	}

	// If a previous realtime session is still attached to the requested thread,
	// stop it and wait for full cleanup before starting the replacement.
	if req.Thread.Session != "" {
		_ = p.StopRealtime(context.Background(), req.Thread.Session, "")
	}

	var (
		srv      *server
		threadID string
		rt       *realtimeSession
	)
	for attempt := 0; attempt < 2; attempt++ {
		p.gate.RLock()
		srv = p.server()
		if srv.exited() {
			p.gate.RUnlock()
			p.afterRun()
			return RealtimeStartResult{}, fmt.Errorf("%w: codex app-server exited: %v", provider.ErrUnavailable, p.exitErr(srv))
		}

		var err error
		threadID, _, err = p.ensureThread(ctx, srv, req.Thread)
		if err != nil {
			p.gate.RUnlock()
			p.afterRun()
			return RealtimeStartResult{}, err
		}

		var prev *realtimeSession
		p.mu.Lock()
		if p.closed {
			p.mu.Unlock()
			p.gate.RUnlock()
			return RealtimeStartResult{}, errors.New("codex provider closed")
		}
		if p.turns[threadID] != nil {
			p.mu.Unlock()
			p.gate.RUnlock()
			p.afterRun()
			return RealtimeStartResult{}, fmt.Errorf("codex thread %s has an active turn; wait for it to finish before starting voice", threadID)
		}
		prev = p.realtime[threadID]
		if prev == nil {
			session := &realtimeSession{
				threadID:        threadID,
				clientSessionID: req.ClientSessionID,
				srv:             srv,
				onEvent:         req.OnEvent,
				sdpCh:           make(chan string, 1),
				errCh:           make(chan string, 1),
				closedCh:        make(chan string, 1),
				stopAck:         make(chan struct{}),
				done:            make(chan struct{}),
				events:          make(chan RealtimeEvent, 64),
			}
			session.releaseFn = func() {
				p.mu.Lock()
				if p.realtime[threadID] == session {
					delete(p.realtime, threadID)
				}
				p.mu.Unlock()
				p.gate.RUnlock()
				p.afterRun()
			}
			p.realtime[threadID] = session
			rt = session
		}
		p.mu.Unlock()

		if rt != nil {
			break
		}
		// Another session was already attached to the resolved threadID; release
		// gate, stop it completely, and retry (re-ensuring the thread on the
		// current app-server in case a restart happened in between).
		p.gate.RUnlock()
		_ = p.StopRealtime(context.Background(), threadID, "")
	}
	if rt == nil {
		return RealtimeStartResult{}, fmt.Errorf("codex thread %s already has an active realtime session", threadID)
	}

	ackFiller := true
	voice := strings.TrimSpace(req.Voice)
	startParams := threadRealtimeStartParams{
		ThreadID:                  threadID,
		OutputModality:            "audio",
		Version:                   "v3",
		Voice:                     voice,
		Transport:                 realtimeTransport{Type: "webrtc", SDP: req.SDP},
		DelegationAckFiller:       &ackFiller,
		RealtimeStartInstructions: strings.TrimSpace(req.StartInstructions),
	}
	if err := srv.rpc.call(ctx, "thread/realtime/start", startParams, nil); err != nil {
		p.sendRealtimeStopAndWait(srv, rt)
		rt.release()
		close(rt.done)
		return RealtimeStartResult{}, p.wrapCallErr("thread/realtime/start", err)
	}

	// Wait for the remote SDP answer from OpenAI (or startup error/close).
	var answerSDP string
	select {
	case answerSDP = <-rt.sdpCh:
	case msg := <-rt.errCh:
		p.sendRealtimeStopAndWait(srv, rt)
		rt.release()
		close(rt.done)
		return RealtimeStartResult{}, fmt.Errorf("codex realtime error: %s", msg)
	case reason := <-rt.closedCh:
		rt.release()
		close(rt.done)
		if reason == "" {
			reason = "closed before SDP answer"
		}
		return RealtimeStartResult{}, fmt.Errorf("codex realtime closed: %s", reason)
	case <-ctx.Done():
		p.sendRealtimeStopAndWait(srv, rt)
		rt.release()
		close(rt.done)
		return RealtimeStartResult{}, ctx.Err()
	case <-srv.done:
		rt.release()
		close(rt.done)
		return RealtimeStartResult{}, fmt.Errorf("%w: codex app-server exited starting realtime: %v", provider.ErrUnavailable, p.exitErr(srv))
	}

	sessionID := rt.effectiveSessionID()

	// Dispatch asynchronous transcript/error/close events without blocking RPC reads.
	go p.watchRealtimeSession(rt)

	p.log.Info("codex realtime started", "thread", threadID, "session", sessionID, "voice", voice)
	return RealtimeStartResult{
		ThreadID:  threadID,
		SessionID: sessionID,
		SDP:       answerSDP,
		Voice:     voice,
	}, nil
}

func (p *Provider) watchRealtimeSession(rt *realtimeSession) {
	defer close(rt.done)
	defer rt.release()

	timer := time.NewTimer(p.cfg.MaxRealtimeDuration)
	defer timer.Stop()

	for {
		select {
		case ev := <-rt.events:
			if rt.onEvent != nil {
				rt.onEvent(ev)
			}
		case reason := <-rt.closedCh:
			p.drainRealtimeEvents(rt)
			if rt.onEvent != nil {
				rt.onEvent(RealtimeEvent{
					Kind:      RealtimeClosed,
					ThreadID:  rt.threadID,
					SessionID: rt.effectiveSessionID(),
					Reason:    reason,
				})
			}
			p.log.Info("codex realtime closed", "thread", rt.threadID, "reason", reason)
			return
		case <-timer.C:
			p.log.Warn("codex realtime session reached max duration, stopping", "thread", rt.threadID, "max", p.cfg.MaxRealtimeDuration)
			p.sendRealtimeStopAndWait(rt.srv, rt)
			p.drainRealtimeEvents(rt)
			if rt.onEvent != nil {
				rt.onEvent(RealtimeEvent{
					Kind:      RealtimeClosed,
					ThreadID:  rt.threadID,
					SessionID: rt.effectiveSessionID(),
					Reason:    "max session duration reached",
				})
			}
			return
		case <-rt.srv.done:
			rt.ackClosed()
			p.drainRealtimeEvents(rt)
			if rt.onEvent != nil {
				rt.onEvent(RealtimeEvent{
					Kind:      RealtimeClosed,
					ThreadID:  rt.threadID,
					SessionID: rt.effectiveSessionID(),
					Reason:    "codex app-server exited",
				})
			}
			return
		}
	}
}

func (p *Provider) drainRealtimeEvents(rt *realtimeSession) {
	for {
		select {
		case ev := <-rt.events:
			if rt.onEvent != nil {
				rt.onEvent(ev)
			}
		default:
			return
		}
	}
}

// StopRealtime stops an active realtime session on threadID and waits until
// Codex acknowledges closure (or times out) and local tracking/locks are
// released. If sessionID is non-empty, only a session with that matching ID is
// stopped.
func (p *Provider) StopRealtime(_ context.Context, threadID, sessionID string) error {
	p.mu.Lock()
	rt := p.realtime[threadID]
	if rt != nil && sessionID != "" && rt.effectiveSessionID() != sessionID {
		rt = nil
	}
	p.mu.Unlock()
	if rt == nil {
		return nil
	}

	// Use an independent context so a client HTTP disconnect cannot abort stop.
	stopCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	err := rt.srv.rpc.call(stopCtx, "thread/realtime/stop", threadRealtimeStopParams{ThreadID: threadID}, nil)

	// Wait briefly for Codex's own thread/realtime/closed notification so a late
	// close cannot arrive after a replacement session registers on this thread.
	select {
	case <-rt.stopAck:
	case <-rt.srv.done:
	case <-time.After(2 * time.Second):
	}
	rt.markClosed("stopped by client")

	// Wait for the watcher goroutine to finish releasing p.realtime[threadID]
	// and p.gate so an immediate follow-up StartRealtime sees clean state.
	select {
	case <-rt.done:
	case <-time.After(5 * time.Second):
	}
	return err
}

func (p *Provider) sendRealtimeStopAndWait(srv *server, rt *realtimeSession) {
	stopCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = srv.rpc.call(stopCtx, "thread/realtime/stop", threadRealtimeStopParams{ThreadID: rt.threadID}, nil)
	select {
	case <-rt.stopAck:
	case <-srv.done:
	case <-time.After(1 * time.Second):
	}
}

func (p *Provider) realtimeSession(threadID string) *realtimeSession {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.realtime[threadID]
}

func (p *Provider) handleRealtimeNotification(method string, params json.RawMessage) {
	switch method {
	case "thread/realtime/started":
		var n threadRealtimeStartedNotification
		if json.Unmarshal(params, &n) != nil {
			return
		}
		if rt := p.realtimeSession(n.ThreadID); rt != nil {
			rt.mu.Lock()
			if n.RealtimeSessionID != "" {
				rt.sessionID = n.RealtimeSessionID
			}
			rt.mu.Unlock()
		}
	case "thread/realtime/sdp":
		var n threadRealtimeSDPNotification
		if json.Unmarshal(params, &n) != nil {
			return
		}
		if rt := p.realtimeSession(n.ThreadID); rt != nil {
			rt.mu.Lock()
			rt.started = true
			rt.mu.Unlock()
			select {
			case rt.sdpCh <- n.SDP:
			default:
			}
		}
	case "thread/realtime/transcript/delta":
		var n threadRealtimeTranscriptDeltaNotification
		if json.Unmarshal(params, &n) != nil || n.Delta == "" {
			return
		}
		if rt := p.realtimeSession(n.ThreadID); rt != nil {
			rt.emit(RealtimeEvent{
				Kind:      RealtimeTranscriptDelta,
				ThreadID:  n.ThreadID,
				SessionID: rt.effectiveSessionID(),
				Role:      n.Role,
				Delta:     n.Delta,
			})
		}
	case "thread/realtime/transcript/done":
		var n threadRealtimeTranscriptDoneNotification
		if json.Unmarshal(params, &n) != nil {
			return
		}
		text := strings.TrimSpace(n.Text)
		if text == "" {
			return
		}
		if rt := p.realtimeSession(n.ThreadID); rt != nil {
			rt.emit(RealtimeEvent{
				Kind:      RealtimeTranscriptDone,
				ThreadID:  n.ThreadID,
				SessionID: rt.effectiveSessionID(),
				Role:      n.Role,
				Text:      text,
			})
		}
	case "thread/realtime/error":
		var n threadRealtimeErrorNotification
		if json.Unmarshal(params, &n) != nil {
			return
		}
		p.log.Warn("codex realtime error", "thread", n.ThreadID, "err", n.Message)
		if rt := p.realtimeSession(n.ThreadID); rt != nil {
			rt.mu.Lock()
			started := rt.started
			rt.mu.Unlock()
			if !started {
				select {
				case rt.errCh <- n.Message:
				default:
				}
			} else {
				rt.emit(RealtimeEvent{
					Kind:      RealtimeError,
					ThreadID:  n.ThreadID,
					SessionID: rt.effectiveSessionID(),
					Message:   n.Message,
				})
			}
		}
	case "thread/realtime/closed":
		var n threadRealtimeClosedNotification
		if json.Unmarshal(params, &n) != nil {
			return
		}
		if rt := p.realtimeSession(n.ThreadID); rt != nil {
			rt.ackClosed()
			rt.markClosed(n.Reason)
		}
	}
}
