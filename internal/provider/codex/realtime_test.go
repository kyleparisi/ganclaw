package codex

import (
	"context"
	"encoding/json"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/provider"
)

func TestStartRealtime(t *testing.T) {
	subject := (*Provider).StartRealtime

	t.Run("Rejects realtime when experimental API is not enabled", func(t *testing.T) {
		server := &fakeAppServer{}
		p := newTestProvider(t, server)

		_, err := subject(p, context.Background(), RealtimeStartRequest{SDP: "v=0\r\n"})

		require.Error(t, err)
		assert.ErrorContains(t, err, "disabled")
	})

	t.Run("Negotiates WebRTC v3 SDP, streams transcripts, blocks idle restart and text turns, and stops cleanly", func(t *testing.T) {
		var gotExp bool
		var gotStart threadRealtimeStartParams
		var stoppedThread string
		var mu sync.Mutex

		server := &fakeAppServer{
			OnInitialize: func(p initializeParams) {
				gotExp = p.Capabilities != nil && p.Capabilities.ExperimentalAPI
			},
			Handle: func(s *fakeAppServer, method string, params json.RawMessage) (any, *rpcError) {
				switch method {
				case "thread/start":
					return threadResult("thread-rt-1"), nil
				case "thread/resume":
					var p threadParams
					require.NoError(t, json.Unmarshal(params, &p))
					return threadResult(p.ThreadID), nil
				case "thread/realtime/start":
					var p threadRealtimeStartParams
					require.NoError(t, json.Unmarshal(params, &p))
					mu.Lock()
					gotStart = p
					mu.Unlock()
					s.NotifyAfterReply("thread/realtime/started", threadRealtimeStartedNotification{
						ThreadID:          p.ThreadID,
						RealtimeSessionID: "rt-sess-1",
						Version:           "v3",
					})
					s.NotifyAfterReply("thread/realtime/sdp", threadRealtimeSDPNotification{
						ThreadID: p.ThreadID,
						SDP:      "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n",
					})
					return map[string]any{}, nil
				case "thread/realtime/stop":
					var p threadRealtimeStopParams
					require.NoError(t, json.Unmarshal(params, &p))
					mu.Lock()
					stoppedThread = p.ThreadID
					mu.Unlock()
					s.NotifyAfterReply("thread/realtime/closed", threadRealtimeClosedNotification{
						ThreadID: p.ThreadID,
						Reason:   "stopped",
					})
					return map[string]any{}, nil
				}
				return nil, nil
			},
		}

		p, err := New(context.Background(), Config{
			Bin:                   "codex-test",
			ClientVersion:         "1.0",
			Exec:                  server.Exec(),
			IdleRestart:           25 * time.Millisecond,
			EnableExperimentalAPI: true,
		})
		require.NoError(t, err)
		t.Cleanup(func() { p.Close() })

		var events []RealtimeEvent
		var evMu sync.Mutex
		res, err := subject(p, context.Background(), RealtimeStartRequest{
			Thread:          provider.Request{Cwd: "/srv/work", Instructions: "Be concise."},
			ClientSessionID: "rt-client-1",
			SDP:             "v=0\r\nclient-offer\r\n",
			Voice:           "marin",
			OnEvent: func(ev RealtimeEvent) {
				evMu.Lock()
				events = append(events, ev)
				evMu.Unlock()
			},
		})
		require.NoError(t, err)

		assert.True(t, gotExp)
		assert.Equal(t, "thread-rt-1", res.ThreadID)
		assert.Equal(t, "rt-client-1", res.SessionID)
		assert.Contains(t, res.SDP, "m=audio")
		assert.Equal(t, "v3", gotStart.Version)
		assert.Equal(t, "webrtc", gotStart.Transport.Type)
		assert.Equal(t, "marin", gotStart.Voice)
		require.NotNil(t, gotStart.DelegationAckFiller)
		assert.True(t, *gotStart.DelegationAckFiller)

		// Active realtime session blocks text turns on the same thread.
		_, err = p.Run(context.Background(), provider.Request{Session: "thread-rt-1", Prompt: "hello"})
		require.Error(t, err)
		assert.ErrorContains(t, err, "active voice session")

		// Active realtime session holds p.gate.RLock(), preventing idle restarts.
		time.Sleep(60 * time.Millisecond)
		assert.Equal(t, 1, server.Starts())

		// Emit live transcript delta and completion.
		server.Notify("thread/realtime/transcript/delta", threadRealtimeTranscriptDeltaNotification{
			ThreadID: "thread-rt-1",
			Role:     "assistant",
			Delta:    "On it",
		})
		server.Notify("thread/realtime/transcript/done", threadRealtimeTranscriptDoneNotification{
			ThreadID: "thread-rt-1",
			Role:     "assistant",
			Text:     "On it, checking your Mac now.",
		})

		require.Eventually(t, func() bool {
			evMu.Lock()
			defer evMu.Unlock()
			return len(events) >= 2
		}, eventually, tick)

		evMu.Lock()
		assert.Equal(t, RealtimeTranscriptDelta, events[0].Kind)
		assert.Equal(t, "On it", events[0].Delta)
		assert.Equal(t, RealtimeTranscriptDone, events[1].Kind)
		assert.Equal(t, "On it, checking your Mac now.", events[1].Text)
		evMu.Unlock()

		// Mismatched sessionID does not stop the active session.
		require.NoError(t, p.StopRealtime(context.Background(), "thread-rt-1", "wrong-session"))
		assert.NotNil(t, p.realtimeSession("thread-rt-1"))

		// Stop with matching sessionID waits for full release.
		require.NoError(t, p.StopRealtime(context.Background(), "thread-rt-1", "rt-client-1"))
		assert.Nil(t, p.realtimeSession("thread-rt-1"))

		mu.Lock()
		assert.Equal(t, "thread-rt-1", stoppedThread)
		mu.Unlock()

		// Immediate follow-up start on the same thread succeeds cleanly.
		res2, err := subject(p, context.Background(), RealtimeStartRequest{
			Thread:          provider.Request{Session: "thread-rt-1", Cwd: "/srv/work"},
			ClientSessionID: "rt-client-2",
			SDP:             "v=0\r\nsecond-offer\r\n",
		})
		require.NoError(t, err)
		assert.Equal(t, "rt-client-2", res2.SessionID)
		require.NoError(t, p.StopRealtime(context.Background(), "thread-rt-1", "rt-client-2"))

		// Once stopped, idle restart is allowed to run again.
		assert.Eventually(t, func() bool { return server.Starts() == 2 }, eventually, tick)
	})

	t.Run("Returns startup realtime error and releases lock", func(t *testing.T) {
		server := &fakeAppServer{
			Handle: func(s *fakeAppServer, method string, params json.RawMessage) (any, *rpcError) {
				switch method {
				case "thread/start":
					return threadResult("thread-err"), nil
				case "thread/realtime/start":
					s.NotifyAfterReply("thread/realtime/error", threadRealtimeErrorNotification{
						ThreadID: "thread-err",
						Message:  "quota exceeded",
					})
					return map[string]any{}, nil
				case "thread/realtime/stop":
					s.NotifyAfterReply("thread/realtime/closed", threadRealtimeClosedNotification{ThreadID: "thread-err"})
					return map[string]any{}, nil
				}
				return nil, nil
			},
		}
		p, err := New(context.Background(), Config{
			Exec:                  server.Exec(),
			EnableExperimentalAPI: true,
		})
		require.NoError(t, err)
		t.Cleanup(func() { p.Close() })

		_, err = subject(p, context.Background(), RealtimeStartRequest{SDP: "v=0\r\n"})

		require.Error(t, err)
		assert.ErrorContains(t, err, "quota exceeded")
		assert.Nil(t, p.realtimeSession("thread-err"))
	})

	t.Run("Server exit mid-session emits closed and releases lock", func(t *testing.T) {
		server := &fakeAppServer{
			Handle: func(s *fakeAppServer, method string, params json.RawMessage) (any, *rpcError) {
				switch method {
				case "thread/start":
					return threadResult("thread-crash"), nil
				case "thread/realtime/start":
					s.NotifyAfterReply("thread/realtime/sdp", threadRealtimeSDPNotification{
						ThreadID: "thread-crash",
						SDP:      "v=0\r\nanswer\r\n",
					})
					return map[string]any{}, nil
				}
				return nil, nil
			},
		}
		p, err := New(context.Background(), Config{
			Exec:                  server.Exec(),
			EnableExperimentalAPI: true,
		})
		require.NoError(t, err)
		t.Cleanup(func() { p.Close() })

		closedCh := make(chan RealtimeEvent, 1)
		_, err = subject(p, context.Background(), RealtimeStartRequest{
			SDP: "v=0\r\noffer\r\n",
			OnEvent: func(ev RealtimeEvent) {
				if ev.Kind == RealtimeClosed {
					closedCh <- ev
				}
			},
		})
		require.NoError(t, err)

		// Kill the underlying fake app-server mid-call.
		p.stop(p.server())

		select {
		case ev := <-closedCh:
			assert.Contains(t, ev.Reason, "exited")
		case <-time.After(2 * time.Second):
			t.Fatal("expected closed event on server exit")
		}
		assert.Eventually(t, func() bool { return p.realtimeSession("thread-crash") == nil }, eventually, tick)
	})
}
