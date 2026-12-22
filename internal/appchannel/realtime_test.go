package appchannel

import (
	"context"
	"net/http"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/provider/codex"
	"github.com/kyleparisi/ganclaw/internal/store"
)

func TestRealtimeEndpoints(t *testing.T) {
	subject := newHarness

	t.Run("Reports realtime capability false when unconfigured and returns 501 on start", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.pair()

		var me struct {
			Capabilities AppCapabilities `json:"capabilities"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/me", nil, &me))
		assert.False(t, me.Capabilities.Realtime)

		var errResp map[string]any
		assert.Equal(t, http.StatusNotImplemented, h.do("POST", "/app/v1/threads/infra/realtime/start", map[string]any{"sdp": "v=0"}, &errResp))
	})

	t.Run("Negotiates SDP, persists Codex session and quiet transcripts, and stops by session ID", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		var emit func(codex.RealtimeEvent)
		var stoppedThread, stoppedSession string
		var gotVoice, gotStartInstr string
		var pushCount int

		h.ch.Push = func(context.Context, store.AppPush, store.AppMessage) (bool, error) {
			pushCount++
			return true, nil
		}
		h.ch.Realtime = &RealtimeBackend{
			DefaultVoice: "marin",
			Start: func(_ context.Context, req codex.RealtimeStartRequest) (codex.RealtimeStartResult, error) {
				assert.Equal(t, "v=0\r\nclient-offer", req.SDP)
				assert.NotEmpty(t, req.ClientSessionID)
				gotVoice = req.Voice
				gotStartInstr = req.StartInstructions
				emit = req.OnEvent
				return codex.RealtimeStartResult{
					ThreadID:  "codex-thread-99",
					SessionID: req.ClientSessionID,
					SDP:       "v=0\r\nserver-answer",
					Voice:     req.Voice,
				}, nil
			},
			Stop: func(_ context.Context, threadID, sessionID string) error {
				stoppedThread = threadID
				stoppedSession = sessionID
				return nil
			},
		}
		h.pair()

		var me struct {
			Capabilities AppCapabilities `json:"capabilities"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/me", nil, &me))
		assert.True(t, me.Capabilities.Realtime)

		var started realtimeStartResponse
		status := h.do("POST", "/app/v1/threads/infra/realtime/start", map[string]any{
			"sdp":           "v=0\r\nclient-offer",
			"short_answers": true,
		}, &started)
		require.Equal(t, http.StatusOK, status)
		assert.NotEmpty(t, started.SessionID)
		assert.Equal(t, "v=0\r\nserver-answer", started.SDP)
		assert.Equal(t, "marin", gotVoice)
		assert.NotEmpty(t, gotStartInstr)

		// Verify codex session was persisted on the thread.
		sessions, err := h.ch.Store.Sessions(context.Background(), ChatKey("infra"))
		require.NoError(t, err)
		assert.Equal(t, "codex-thread-99", sessions["codex"])

		// Emit completed transcripts and verify they persist quietly (no APNs push).
		require.NotNil(t, emit)
		emit(codex.RealtimeEvent{Kind: codex.RealtimeTranscriptDone, Role: "user", Text: "Check my Mac"})
		emit(codex.RealtimeEvent{Kind: codex.RealtimeTranscriptDone, Role: "assistant", Text: "Looking at your screen now."})

		var msgs struct {
			Messages []store.AppMessage `json:"messages"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/threads/infra/messages", nil, &msgs))
		require.Len(t, msgs.Messages, 2)
		assert.Equal(t, store.RoleUser, msgs.Messages[0].Role)
		assert.Equal(t, "Check my Mac", msgs.Messages[0].Text)
		assert.Equal(t, store.RoleAgent, msgs.Messages[1].Role)
		assert.Equal(t, "Looking at your screen now.", msgs.Messages[1].Text)
		assert.Equal(t, 0, pushCount, "spoken transcripts must not trigger APNs push notifications")

		// Stale session_id does not stop the active call.
		var okResp map[string]any
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/realtime/stop", map[string]any{"session_id": "old-sess"}, &okResp))
		assert.Empty(t, stoppedThread)

		// Matching session_id stops the active call.
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/realtime/stop", map[string]any{"session_id": started.SessionID}, &okResp))
		assert.Equal(t, "codex-thread-99", stoppedThread)
		assert.Equal(t, started.SessionID, stoppedSession)
	})

	t.Run("Rejects missing SDP offer", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.Realtime = &RealtimeBackend{
			Start: func(context.Context, codex.RealtimeStartRequest) (codex.RealtimeStartResult, error) {
				t.Fatal("should not invoke backend on empty SDP")
				return codex.RealtimeStartResult{}, nil
			},
			Stop: func(context.Context, string, string) error { return nil },
		}
		h.pair()

		var errResp map[string]any
		assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/threads/infra/realtime/start", map[string]any{"sdp": "   "}, &errResp))
	})

	t.Run("Serializes concurrent starts per agent so the second start cleanly replaces the first", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		firstInStart := make(chan struct{})
		releaseFirst := make(chan struct{})
		var activeSession string
		var starts []string

		h.ch.Realtime = &RealtimeBackend{
			Start: func(_ context.Context, req codex.RealtimeStartRequest) (codex.RealtimeStartResult, error) {
				starts = append(starts, req.ClientSessionID)
				if len(starts) == 1 {
					close(firstInStart)
					<-releaseFirst
				} else {
					// Second start observes the first start's persisted codex thread.
					assert.Equal(t, "thread-serial", req.Thread.Session)
				}
				activeSession = req.ClientSessionID
				return codex.RealtimeStartResult{
					ThreadID:  "thread-serial",
					SessionID: req.ClientSessionID,
					SDP:       "v=0\r\nanswer",
				}, nil
			},
			Stop: func(_ context.Context, _ string, sid string) error {
				if activeSession == sid {
					activeSession = ""
				}
				return nil
			},
		}
		h.pair()

		firstResp := make(chan realtimeStartResponse, 1)
		go func() {
			var r realtimeStartResponse
			assert.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/realtime/start", map[string]any{"sdp": "v=0\r\n1"}, &r))
			firstResp <- r
		}()
		<-firstInStart

		secondDone := make(chan realtimeStartResponse, 1)
		go func() {
			var r realtimeStartResponse
			assert.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/realtime/start", map[string]any{"sdp": "v=0\r\n2"}, &r))
			secondDone <- r
		}()

		close(releaseFirst)
		r1 := <-firstResp
		r2 := <-secondDone

		require.Len(t, starts, 2)
		assert.NotEqual(t, r1.SessionID, r2.SessionID)
		assert.Equal(t, r2.SessionID, activeSession)

		var okResp map[string]any
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/realtime/stop", map[string]any{"session_id": r2.SessionID}, &okResp))
		assert.Empty(t, activeSession)
	})
}
