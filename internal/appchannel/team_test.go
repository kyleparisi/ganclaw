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

func TestAgentParentMetadataAndIgnoreEndpoint(t *testing.T) {
	subject := (*harness).do

	t.Run("Exposes parent and parent_ignored in /app/v1/agents, toggles via PUT, and broadcasts agent_prefs", func(t *testing.T) {
		h := newHarness(t, func(provider.Request) string { return "ok" })
		h.pair()
		h.ch.Agents["sales"] = agent.Agent{Name: "sales", Workspace: t.TempDir(), Parent: "infra"}

		sub := h.ch.hub.subscribe()
		defer h.ch.hub.unsubscribe(sub)

		var inbox struct {
			Agents []AgentSummary `json:"agents"`
		}
		require.Equal(t, http.StatusOK, subject(h, "GET", "/app/v1/agents", nil, &inbox))
		byName := map[string]AgentSummary{}
		for _, a := range inbox.Agents {
			byName[a.Name] = a
		}
		assert.Equal(t, "infra", byName["sales"].Parent)
		assert.False(t, byName["sales"].ParentIgnored)

		var resp struct {
			OK            bool   `json:"ok"`
			Agent         string `json:"agent"`
			Parent        string `json:"parent"`
			ParentIgnored bool   `json:"parent_ignored"`
		}
		require.Equal(t, http.StatusOK, subject(h, "PUT", "/app/v1/agents/sales/parent-ignored", map[string]bool{"ignored": true}, &resp))
		assert.True(t, resp.OK)
		assert.Equal(t, "sales", resp.Agent)
		assert.Equal(t, "infra", resp.Parent)
		assert.True(t, resp.ParentIgnored)

		select {
		case event := <-sub.ch:
			assert.Equal(t, "agent_prefs", event.Type)
			assert.Equal(t, "sales", event.Agent)
			require.NotNil(t, event.ParentIgnored)
			assert.True(t, *event.ParentIgnored)
		case <-time.After(time.Second):
			t.Fatal("missing agent_prefs event")
		}

		require.Equal(t, http.StatusOK, subject(h, "GET", "/app/v1/agents", nil, &inbox))
		byName = map[string]AgentSummary{}
		for _, a := range inbox.Agents {
			byName[a.Name] = a
		}
		assert.True(t, byName["sales"].ParentIgnored)

		// Rejects standalone agent, unknown agent, and unauthenticated requests.
		assert.Equal(t, http.StatusBadRequest, subject(h, "PUT", "/app/v1/agents/infra/parent-ignored", map[string]bool{"ignored": true}, nil))
		assert.Equal(t, http.StatusNotFound, subject(h, "PUT", "/app/v1/agents/missing/parent-ignored", map[string]bool{"ignored": true}, nil))
		h.token = ""
		assert.Equal(t, http.StatusUnauthorized, subject(h, "PUT", "/app/v1/agents/sales/parent-ignored", map[string]bool{"ignored": false}, nil))
	})

	t.Run("SetAgentParent enforces depth-1 and clears parent_ignored from /app/v1/agents when unparented", func(t *testing.T) {
		h := newHarness(t, func(provider.Request) string { return "ok" })
		h.pair()
		h.ch.Agents["sales"] = agent.Agent{Name: "sales", Workspace: t.TempDir()}
		h.ch.Agents["support"] = agent.Agent{Name: "support", Workspace: t.TempDir()}

		assert.ErrorIs(t, h.ch.SetAgentParent("missing", "infra"), ErrUnknownAgent)
		assert.Error(t, h.ch.SetAgentParent("sales", "sales"))
		assert.Error(t, h.ch.SetAgentParent("sales", "missing"))
		require.NoError(t, h.ch.SetAgentParent("sales", "infra"))
		// Depth-1: neither a report can parent another nor a parent can become a report.
		assert.Error(t, h.ch.SetAgentParent("support", "sales"))
		assert.Error(t, h.ch.SetAgentParent("infra", "support"))

		require.Equal(t, http.StatusOK, subject(h, "PUT", "/app/v1/agents/sales/parent-ignored", map[string]bool{"ignored": true}, nil))
		require.NoError(t, h.ch.SetAgentParent("sales", ""))

		var inbox struct {
			Agents []AgentSummary `json:"agents"`
		}
		require.Equal(t, http.StatusOK, subject(h, "GET", "/app/v1/agents", nil, &inbox))
		byName := map[string]AgentSummary{}
		for _, a := range inbox.Agents {
			byName[a.Name] = a
		}
		assert.Empty(t, byName["sales"].Parent)
		assert.False(t, byName["sales"].ParentIgnored)
	})
}
