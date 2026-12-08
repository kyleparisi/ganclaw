package appchannel

import (
	"context"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/agent"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
)

func TestTeamPulseInjection(t *testing.T) {
	subject := (*harness).do

	t.Run("Prepends TeamPulse after drive/voice prefixes while leaving stored text and slash commands untouched", func(t *testing.T) {
		var mu sync.Mutex
		var prompts []string
		done := make(chan struct{}, 2)
		h := newHarness(t, func(req provider.Request) string {
			mu.Lock()
			prompts = append(prompts, req.Prompt)
			mu.Unlock()
			done <- struct{}{}
			return "All caught up."
		})
		h.pair()
		h.ch.TeamPulse = func(ctx context.Context, agentName string) string {
			if agentName == "infra" {
				return "[Team pulse: sales (2 unread, latest id=9)]"
			}
			return ""
		}

		var sent struct {
			Message store.AppMessage `json:"message"`
		}
		require.Equal(t, http.StatusOK, subject(h, "POST", "/app/v1/threads/infra/messages", map[string]any{
			"text":  "What needs my eye?",
			"voice": true,
		}, &sent))
		assert.Equal(t, "What needs my eye?", sent.Message.Text)

		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for turn")
		}

		mu.Lock()
		require.Len(t, prompts, 1)
		p := prompts[0]
		mu.Unlock()
		assert.True(t, strings.HasPrefix(p, VoicePrefix), "VoicePrefix stays at the start")
		assert.Contains(t, p, "[Team pulse: sales (2 unread, latest id=9)]\n\nWhat needs my eye?")

		// Bare slash commands bypass TeamPulse so /new still resets the session.
		require.Equal(t, http.StatusOK, subject(h, "POST", "/app/v1/threads/infra/messages", map[string]any{
			"text": "/new",
		}, &sent))
		require.Eventually(t, func() bool {
			msgs, err := h.ch.Store.AppMessages(context.Background(), "infra", 0, 20)
			if err != nil {
				return false
			}
			for _, m := range msgs {
				if m.Role != store.RoleUser && strings.Contains(m.Text, "Started a new conversation") {
					return true
				}
			}
			return false
		}, 3*time.Second, 20*time.Millisecond)
		mu.Lock()
		assert.Len(t, prompts, 1, "/new must not reach the provider")
		mu.Unlock()
	})
}

func TestSendFromParent(t *testing.T) {
	subject := (*Channel).SendFromParent
	ctx := context.Background()

	t.Run("Posts into the report's main thread, answers approval buttons, and runs OnReply with the final message", func(t *testing.T) {
		var mu sync.Mutex
		var gotPrompt string
		h := newHarness(t, func(req provider.Request) string {
			mu.Lock()
			gotPrompt = req.Prompt
			mu.Unlock()
			return "Confirmed, holding until tonight."
		})

		orig, err := h.ch.PostMessage(ctx, store.AppMessage{
			Thread:  "infra",
			Role:    store.RoleAgent,
			Text:    "Ship now?",
			Actions: []string{"Approve", "Wait"},
		})
		require.NoError(t, err)

		replied := make(chan *store.AppMessage, 1)
		sent, err := subject(h.ch, ctx, ParentSendRequest{
			Agent:   "infra",
			Parent:  "coo",
			Text:    "Wait",
			ReplyTo: orig.ID,
			OnReply: func(reply *store.AppMessage, res router.TurnResult) {
				require.NoError(t, res.Err)
				replied <- reply
			},
		})
		require.NoError(t, err)
		assert.Equal(t, "[Via coo] Wait", sent.Text)
		assert.Equal(t, orig.ID, sent.ReplyTo)

		updatedOrig, err := h.ch.Store.AppMessage(ctx, orig.ID)
		require.NoError(t, err)
		assert.Equal(t, "Wait", updatedOrig.Answer, "matching action button is recorded as answered")

		var reply *store.AppMessage
		select {
		case reply = <-replied:
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for OnReply")
		}
		require.NotNil(t, reply)
		assert.Equal(t, "infra", reply.Thread)
		assert.Equal(t, "Confirmed, holding until tonight.", reply.Text)

		mu.Lock()
		assert.Contains(t, gotPrompt, "[Instruction from coo on behalf of the user:]")
		assert.Contains(t, gotPrompt, "[Replying to your earlier message:]")
		mu.Unlock()
	})

	t.Run("Rejects invalid reply_to and rolls back durable inbox when router queue is full", func(t *testing.T) {
		h := newHarness(t, func(provider.Request) string { return "ok" })

		_, err := subject(h.ch, ctx, ParentSendRequest{Agent: "infra", Parent: "coo", Text: "hi", ReplyTo: 999})
		assert.ErrorIs(t, err, ErrInvalidReplyTo)

		h.ch.Submit = func(router.Message) bool { return false }
		_, err = subject(h.ch, ctx, ParentSendRequest{Agent: "infra", Parent: "coo", Text: "hi"})
		assert.ErrorIs(t, err, ErrQueueFull)

		pending, err := h.ch.Store.AppInbox(ctx)
		require.NoError(t, err)
		assert.Empty(t, pending, "rejected parent send must not stay stuck in app_inbox")
	})

	t.Run("Restores queued parent directives across restarts without batching and preserves OnParentReply", func(t *testing.T) {
		st := store.NewTestStore(t)
		_, err := st.AddAppInboxParentMessage(ctx,
			store.AppMessage{Thread: "infra", Role: store.RoleUser, Text: "[Via coo] Check deploy"},
			"[Instruction from coo on behalf of the user:]\n\nCheck deploy",
			"coo",
		)
		require.NoError(t, err)

		var submitted []router.Message
		var mu sync.Mutex
		ch := &Channel{
			Agents:   map[string]agent.Agent{"infra": {Name: "infra", Workspace: t.TempDir()}},
			Store:    st,
			FilesDir: t.TempDir(),
			Submit: func(m router.Message) bool {
				mu.Lock()
				submitted = append(submitted, m)
				mu.Unlock()
				return true
			},
		}
		gotCallback := make(chan struct{}, 1)
		ch.OnParentReply = func(parent, report string, reply *store.AppMessage, res router.TurnResult) {
			assert.Equal(t, "coo", parent)
			assert.Equal(t, "infra", report)
			require.NotNil(t, reply)
			assert.Equal(t, "Deploy is healthy.", reply.Text)
			gotCallback <- struct{}{}
		}

		require.NoError(t, ch.Start(ctx))

		mu.Lock()
		require.Len(t, submitted, 1)
		m := submitted[0]
		mu.Unlock()
		assert.False(t, m.Batch, "restored parent directive must stay unbatched")
		require.NoError(t, m.Reply(ctx, "Deploy is healthy."))
		m.OnDone(router.TurnResult{Text: "Deploy is healthy."})

		select {
		case <-gotCallback:
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for restored OnParentReply callback")
		}
	})
}
