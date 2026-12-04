package gateway

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/agent"
	"github.com/kyleparisi/ganclaw/internal/api"
	"github.com/kyleparisi/ganclaw/internal/appchannel"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
	"github.com/kyleparisi/ganclaw/internal/telegram"
)

// sentMessages fakes the Telegram API and records sendMessage texts.
type sentMessages struct {
	mu      sync.Mutex
	msgs    []string
	actions int
}

func (s *sentMessages) client() *telegram.Client {
	return &telegram.Client{Token: "1:t", HTTP: telegram.HTTPClient{Do: func(req *http.Request) (*http.Response, error) {
		var body struct {
			ChatID int64  `json:"chat_id"`
			Text   string `json:"text"`
		}
		_ = json.NewDecoder(req.Body).Decode(&body)
		if strings.HasSuffix(req.URL.Path, "/sendChatAction") {
			s.mu.Lock()
			s.actions++
			s.mu.Unlock()
		}
		if strings.HasSuffix(req.URL.Path, "/sendMessage") {
			s.mu.Lock()
			s.msgs = append(s.msgs, body.Text)
			s.mu.Unlock()
		}
		return &http.Response{StatusCode: 200, Body: jsonBody(`{"ok":true,"result":{"message_id":1}}`)}, nil
	}}}
}

func (s *sentMessages) all() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.msgs...)
}

func (s *sentMessages) actionCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.actions
}

type runFunc func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error)

func newGateway(t *testing.T, sent *sentMessages, run runFunc) (*Gateway, *store.Store) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	db := store.NewTestStore(t)
	agents := map[string]agent.Agent{
		"assistant": {Name: "assistant", Workspace: "/ws/assistant"},
		"support":   {Name: "support", Workspace: "/ws/support"},
	}
	r := router.New(ctx, router.Config{Agents: agents, Store: db, Run: run})
	t.Cleanup(func() { cancel(); r.Wait() })
	return &Gateway{
		Ctx:    ctx,
		Router: r,
		Agents: agents,
		Bots:   map[string]*telegram.Bot{"assistant": {Name: "assistant", Agent: "assistant", Client: sent.client()}},
	}, db
}

func TestGatewaySend(t *testing.T) {
	t.Run("Sends through the named bot", func(t *testing.T) {
		sent := &sentMessages{}
		subject, _ := newGateway(t, sent, nil)

		err := subject.Send(context.Background(), api.Target{Channel: "telegram", Bot: "assistant", Chat: 111}, "hello")

		require.NoError(t, err)
		assert.Equal(t, []string{"hello"}, sent.all())
	})

	t.Run("Unknown bot", func(t *testing.T) {
		subject, _ := newGateway(t, &sentMessages{}, nil)

		err := subject.Send(context.Background(), api.Target{Bot: "ghost"}, "hello")

		var e *api.Error
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeUnknownBot, e.Code)
	})
}

func TestGatewayRun(t *testing.T) {
	ctx := context.Background()

	t.Run("Delivered run streams to the chat and joins its conversation", func(t *testing.T) {
		sent := &sentMessages{}
		subject, db := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			assert.Equal(t, "/ws/assistant", req.Cwd)
			sessions["claude"] = "k-1"
			return "claude", provider.Result{Text: "New lead: looks legit."}, nil
		})
		target := &api.Target{Channel: "telegram", Bot: "assistant", Chat: 111}

		res, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "review lead"}, target)

		require.NoError(t, err)
		assert.Equal(t, "claude", res.Provider)
		assert.Equal(t, "New lead: looks legit.", res.Text)
		assert.Equal(t, []string{"New lead: looks legit."}, sent.all())
		s, _ := db.Sessions(ctx, "telegram:assistant:111")
		assert.Equal(t, provider.Sessions{"claude": "k-1"}, s, "the user can reply in Telegram with context")
	})

	t.Run("Async handoff to Telegram joins the chat's conversation", func(t *testing.T) {
		sent := &sentMessages{}
		subject, db := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			sessions["claude"] = "k-handoff"
			return "claude", provider.Result{Text: "Drafted the reply."}, nil
		})
		target := &api.Target{Channel: "telegram", Bot: "assistant", Chat: 111}

		_, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "draft", Async: true}, target)

		require.NoError(t, err)
		require.Eventually(t, func() bool { return len(sent.all()) == 1 }, 2*time.Second, 5*time.Millisecond)
		require.Eventually(t, func() bool {
			s, _ := db.Sessions(ctx, "telegram:assistant:111")
			return s["claude"] == "k-handoff"
		}, 2*time.Second, 5*time.Millisecond, "the contact can reply to the result with context")
	})

	t.Run("Delivered run with a session keeps its own conversation", func(t *testing.T) {
		sent := &sentMessages{}
		subject, db := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			sessions["claude"] = "k-daily"
			return "claude", provider.Result{Text: "Daily task done."}, nil
		})

		_, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "p", Session: "daily-task-2026-09-30"},
			&api.Target{Bot: "assistant", Chat: 111})

		require.NoError(t, err)
		assert.Equal(t, []string{"Daily task done."}, sent.all(), "still delivered to the chat")
		chat, _ := db.Sessions(ctx, "telegram:assistant:111")
		job, _ := db.Sessions(ctx, "job:assistant:daily-task-2026-09-30")
		assert.Empty(t, chat, "the chat's own conversation is untouched")
		assert.Equal(t, provider.Sessions{"claude": "k-daily"}, job)
	})

	t.Run("Another agent on the bot gets its own conversation", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			assert.Equal(t, "/ws/support", req.Cwd)
			sessions["codex"] = "c-z"
			return "codex", provider.Result{Text: "ok"}, nil
		})

		_, err := subject.Run(ctx, api.RunRequest{Agent: "support", Prompt: "p"}, &api.Target{Bot: "assistant", Chat: 111})

		require.NoError(t, err)
		s, _ := db.Sessions(ctx, "telegram:assistant:111:support")
		assert.Equal(t, provider.Sessions{"codex": "c-z"}, s)
	})

	t.Run("Undelivered runs use named or one-off job conversations", func(t *testing.T) {
		sent := &sentMessages{}
		var seen []provider.Sessions
		subject, _ := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			seen = append(seen, provider.Sessions{"claude": sessions["claude"]})
			sessions["claude"] = "k-" + req.Prompt
			return "claude", provider.Result{Text: "reply " + req.Prompt}, nil
		})

		r1, _ := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "1", Session: "lead-triage"}, nil)
		subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "2", Session: "lead-triage"}, nil)
		subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "3"}, nil)

		assert.Equal(t, "reply 1", r1.Text)
		assert.Equal(t, []provider.Sessions{{"claude": ""}, {"claude": "k-1"}, {"claude": ""}}, seen, "named sessions continue; one-offs start fresh")
		assert.Empty(t, sent.all(), "undelivered runs don't message anyone")
	})

	t.Run("Unknown agent or bot is rejected before queueing", func(t *testing.T) {
		subject, _ := newGateway(t, &sentMessages{}, nil)

		_, err1 := subject.Run(ctx, api.RunRequest{Agent: "ghost", Prompt: "p"}, nil)
		_, err2 := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "p"}, &api.Target{Bot: "ghost", Chat: 1})

		var e *api.Error
		require.ErrorAs(t, err1, &e)
		assert.Equal(t, api.CodeUnknownAgent, e.Code)
		require.ErrorAs(t, err2, &e)
		assert.Equal(t, api.CodeUnknownBot, e.Code)
	})

	t.Run("Caller cancellation stops the turn", func(t *testing.T) {
		started := make(chan struct{})
		subject, _ := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			close(started)
			<-ctx.Done()
			return "", provider.Result{}, ctx.Err()
		})
		cctx, cancel := context.WithCancel(ctx)
		go func() { <-started; cancel() }()

		res, err := subject.Run(cctx, api.RunRequest{Agent: "assistant", Prompt: "long"}, nil)

		require.NoError(t, err)
		assert.ErrorIs(t, res.Err, context.Canceled)
	})
}

func TestGatewayQuietAndAsync(t *testing.T) {
	ctx := context.Background()
	target := &api.Target{Bot: "assistant", Chat: 111}

	t.Run("Quiet runs drop NO_REPLY and deliver real news once, unstreamed", func(t *testing.T) {
		sent := &sentMessages{}
		replies := []string{"NO_REPLY", " `HEARTBEAT_OK`. ", "Your domain renews tomorrow."}
		i := 0
		subject, _ := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			assert.Nil(t, req.OnDelta, "quiet runs are not streamed")
			r := replies[i]
			i++
			return "claude", provider.Result{Text: r}, nil
		})

		for range replies {
			_, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "event", Quiet: true}, target)
			require.NoError(t, err)
		}

		assert.Equal(t, []string{"Your domain renews tomorrow."}, sent.all())
	})

	t.Run("Quiet runs still report failures", func(t *testing.T) {
		sent := &sentMessages{}
		subject, _ := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			return "", provider.Result{}, errors.New("boom")
		})

		subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "event", Quiet: true}, target)

		assert.Equal(t, []string{"Something went wrong: boom"}, sent.all())
	})

	t.Run("Async runs return at once and deliver later", func(t *testing.T) {
		sent := &sentMessages{}
		release := make(chan struct{})
		subject, _ := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			<-release
			return "claude", provider.Result{Text: "done later"}, nil
		})

		res, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "p", Async: true}, target)

		require.NoError(t, err)
		assert.NotEmpty(t, res.TaskID)
		assert.Empty(t, res.Text)
		assert.NoError(t, res.Err)
		assert.Empty(t, sent.all())
		close(release)
		assert.Eventually(t, func() bool { return len(sent.all()) == 1 }, 2*time.Second, 5*time.Millisecond)
	})

	t.Run("Heartbeat tasks are appended to the prompt", func(t *testing.T) {
		ws := t.TempDir()
		require.NoError(t, os.WriteFile(filepath.Join(ws, "HEARTBEAT.md"), []byte("# HEARTBEAT.md\n\n- Check email for new invoices\n"), 0o600))
		var prompt string
		subject, _ := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			prompt = req.Prompt
			return "claude", provider.Result{Text: "NO_REPLY"}, nil
		})
		subject.Agents["assistant"] = agent.Agent{Name: "assistant", Workspace: ws}

		subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "event text", Heartbeat: true}, nil)

		assert.Equal(t, "event text\n\nAlso do your standing heartbeat tasks (from HEARTBEAT.md):\n- Check email for new invoices", prompt)
	})
}

func TestWithHeartbeat(t *testing.T) {
	subject := WithHeartbeat

	t.Run("Comment-only or missing files add nothing", func(t *testing.T) {
		ws := t.TempDir()
		assert.Equal(t, "p", subject("p", ws))
		require.NoError(t, os.WriteFile(filepath.Join(ws, "HEARTBEAT.md"), []byte("# HEARTBEAT.md\n\n# Keep this file empty\n<!-- note -->\n"), 0o600))
		assert.Equal(t, "p", subject("p", ws))
	})
}

func TestAgentBot(t *testing.T) {
	t.Run("Finds the bot serving an agent", func(t *testing.T) {
		subject, _ := newGateway(t, &sentMessages{}, nil)
		assert.Equal(t, "assistant", subject.AgentBot("assistant"))
		assert.Equal(t, "", subject.AgentBot("support"))
	})
}

func TestListAgents(t *testing.T) {
	t.Run("Agents sorted, with their bots, plus contacts", func(t *testing.T) {
		subject, _ := newGateway(t, &sentMessages{}, nil)

		got := subject.ListAgents([]string{"alex"})(context.Background())

		assert.Equal(t, api.AgentsResponse{
			Agents:   []api.AgentInfo{{Name: "assistant", Bot: "assistant"}, {Name: "support"}},
			Contacts: []string{"alex"},
		}, got)
	})
}

func TestHealth(t *testing.T) {
	t.Run("Bots, providers and probes", func(t *testing.T) {
		up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("{}")) }))
		defer up.Close()
		notFound := httptest.NewServer(http.NotFoundHandler())
		defer notFound.Close()
		subject, _ := newGateway(t, &sentMessages{}, nil)
		status := func(context.Context) []provider.Status {
			return []provider.Status{{Provider: "claude", Available: true}}
		}

		got := subject.Health("v1", status, []Probe{
			{Name: "up", URL: up.URL},
			{Name: "404", URL: notFound.URL},
			{Name: "down", URL: "http://127.0.0.1:1/"},
		}, nil)(context.Background())

		assert.Equal(t, "v1", got.Version)
		assert.Equal(t, []provider.Status{{Provider: "claude", Available: true}}, got.Providers)
		require.Len(t, got.Bots, 1)
		assert.Equal(t, "assistant", got.Bots[0].Name)
		assert.False(t, got.Bots[0].Running, "the test bot was never started")
		require.Len(t, got.Probes, 3)
		assert.Equal(t, api.ProbeResult{Name: "up", OK: true}, got.Probes[0])
		assert.Equal(t, api.ProbeResult{Name: "404", Error: "HTTP 404"}, got.Probes[1])
		assert.False(t, got.Probes[2].OK)
		assert.Contains(t, got.Probes[2].Error, "connection refused")
	})
}

func TestJobKey(t *testing.T) {
	t.Run("Named and one-off keys", func(t *testing.T) {
		assert.Equal(t, "job:sales:lead-triage", JobKey("sales", "lead-triage"))
		a, b := JobKey("x", ""), JobKey("x", "")
		assert.NotEqual(t, a, b)
		assert.True(t, strings.HasPrefix(a, "job:x:once:"))
	})
}

var _ = time.Second

func TestGatewayQuietTyping(t *testing.T) {
	subject := (*Gateway).Run

	t.Run("Quiet background heartbeat sends no chat actions", func(t *testing.T) {
		sent := &sentMessages{}
		started := make(chan struct{})
		release := make(chan struct{})
		g, _ := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			assert.Nil(t, req.OnDelta)
			close(started)
			select {
			case <-release:
			case <-ctx.Done():
			}
			return "claude", provider.Result{Text: "HEARTBEAT_OK"}, nil
		})
		_, err := subject(g, context.Background(), api.RunRequest{Agent: "assistant", Prompt: "background", Session: "heartbeat", Quiet: true, Heartbeat: true, Async: true}, &api.Target{Bot: "assistant", Chat: 111})
		require.NoError(t, err)
		select {
		case <-started:
		case <-time.After(2 * time.Second):
			t.Fatal("background job did not start")
		}
		close(release)
		require.Eventually(t, func() bool { return g.Router.Active() == 0 }, 2*time.Second, 5*time.Millisecond)
		assert.Zero(t, sent.actionCount(), "quiet jobs must never call sendChatAction")
		assert.Empty(t, sent.all(), "heartbeat reply stays suppressed")
	})

	t.Run("Quiet job adds no chat actions while an interactive conversation overlaps", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		db := store.NewTestStore(t)
		agents := map[string]agent.Agent{"support": {Name: "support", Workspace: t.TempDir()}}
		interactiveStarted := make(chan struct{})
		quietStarted := make(chan struct{})
		interactiveRelease := make(chan struct{})
		quietRelease := make(chan struct{})
		interactiveDone := make(chan router.TurnResult, 1)
		quietDone := make(chan error, 1)
		typed := make(chan struct{})
		var firstTyping sync.Once
		var interactiveActions, quietActions atomic.Int32
		type interactiveTypingKey struct{}
		client := &telegram.Client{Token: "1:t", HTTP: telegram.HTTPClient{Do: func(req *http.Request) (*http.Response, error) {
			if strings.HasSuffix(req.URL.Path, "/sendChatAction") {
				var body struct {
					ChatID int64  `json:"chat_id"`
					Action string `json:"action"`
				}
				assert.NoError(t, json.NewDecoder(req.Body).Decode(&body))
				assert.Equal(t, int64(111), body.ChatID)
				assert.Equal(t, "typing", body.Action)
				if req.Context().Value(interactiveTypingKey{}) == true {
					interactiveActions.Add(1)
					firstTyping.Do(func() { close(typed) })
				} else {
					quietActions.Add(1)
				}
			}
			return &http.Response{StatusCode: 200, Body: jsonBody(`{"ok":true,"result":{"message_id":1}}`)}, nil
		}}}
		bot := &telegram.Bot{Name: "support", Agent: "support", Client: client}
		r := router.New(ctx, router.Config{Agents: agents, Store: db, TypingInterval: 5 * time.Millisecond, Run: func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			switch req.Prompt {
			case "interactive":
				assert.NotNil(t, req.OnDelta)
				close(interactiveStarted)
				select {
				case <-interactiveRelease:
				case <-ctx.Done():
				}
				return "claude", provider.Result{Text: "Interactive answer."}, nil
			case "background":
				assert.Nil(t, req.OnDelta)
				close(quietStarted)
				select {
				case <-quietRelease:
				case <-ctx.Done():
				}
				return "claude", provider.Result{Text: "HEARTBEAT_OK"}, nil
			default:
				t.Errorf("unexpected prompt %q", req.Prompt)
				return "", provider.Result{}, nil
			}
		}})
		t.Cleanup(func() { cancel(); r.Wait() })
		g := &Gateway{Ctx: ctx, Router: r, Agents: agents, Bots: map[string]*telegram.Bot{"support": bot}}
		interactive := bot.Message(111, "support", "interactive")
		// Tag interactive typing requests so same-chat quiet requests can be identified.
		typing := interactive.Typing
		interactive.Typing = func(ctx context.Context) error { return typing(context.WithValue(ctx, interactiveTypingKey{}, true)) }
		interactive.OnDone = func(res router.TurnResult) { interactiveDone <- res }
		require.True(t, r.Submit(interactive))
		select {
		case <-interactiveStarted:
		case <-time.After(2 * time.Second):
			t.Fatal("interactive conversation did not start")
		}
		select {
		case <-typed:
		case <-time.After(2 * time.Second):
			t.Fatal("interactive typing did not start")
		}
		go func() {
			_, err := subject(g, ctx, api.RunRequest{Agent: "support", Prompt: "background", Session: "heartbeat", Quiet: true}, &api.Target{Bot: "support", Chat: 111})
			quietDone <- err
		}()
		select {
		case <-quietStarted:
		case <-time.After(2 * time.Second):
			t.Fatal("quiet job did not overlap interactive conversation")
		}
		assert.Equal(t, 2, r.Active(), "both conversations are running for the same Telegram chat")
		close(interactiveRelease)
		select {
		case res := <-interactiveDone:
			assert.NoError(t, res.Err)
		case <-time.After(2 * time.Second):
			t.Fatal("interactive conversation did not finish")
		}
		count := interactiveActions.Load()
		close(quietRelease)
		select {
		case err := <-quietDone:
			require.NoError(t, err)
		case <-time.After(2 * time.Second):
			t.Fatal("quiet job did not finish")
		}
		assert.Positive(t, count, "interactive typing remains enabled")
		assert.Equal(t, count, interactiveActions.Load(), "interactive typing stops when that conversation finishes")
		assert.Zero(t, quietActions.Load(), "quiet job sends no chat actions during overlap or after the interactive reply")
	})
}

func withApp(t *testing.T, g *Gateway, db *store.Store) *appchannel.Channel {
	t.Helper()
	app := &appchannel.Channel{Agents: g.Agents, Store: db, Submit: g.Router.Submit, FilesDir: t.TempDir()}
	require.NoError(t, app.Start(context.Background()))
	g.App = app
	return app
}

func TestGatewayApp(t *testing.T) {
	ctx := context.Background()

	t.Run("Existing notification is recorded as a job without running an agent", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, func(context.Context, provider.Sessions, provider.Request) (string, provider.Result, error) {
			t.Fatal("posting an existing notification must not run an agent")
			return "", provider.Result{}, nil
		})
		withApp(t, subject, db)
		target := api.Target{Channel: "app", Bot: "assistant"}
		require.NoError(t, subject.SendJob(ctx, target, "Daily check complete", "daily-check", false))
		require.NoError(t, subject.SendJob(ctx, target, "Disk check failed", "daily-check", true))
		runs, err := db.AppJobRuns(ctx, "daily-check", 10)
		require.NoError(t, err)
		require.Len(t, runs, 2)
		assert.Equal(t, "assistant", runs[1].Thread)
		assert.Equal(t, "Daily check complete", runs[1].Text)
		assert.Equal(t, store.StatusDone, runs[1].Status)
		assert.Equal(t, store.StatusError, runs[0].Status, "a failed run shows as failed")
	})

	t.Run("Scheduled run stays in Jobs history", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			sessions["codex"] = "t-1"
			return "codex", provider.Result{Text: "2 timeouts overnight."}, nil
		})
		withApp(t, subject, db)
		target := &api.Target{Channel: "app", Bot: "assistant"}

		res, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "check logs", Session: "nightly"}, target)

		require.NoError(t, err)
		assert.Equal(t, "2 timeouts overnight.", res.Text)
		msgs, err := db.AppMessages(ctx, "assistant", 0, 10)
		require.NoError(t, err)
		assert.Empty(t, msgs)
		msgs, err = db.AppJobRuns(ctx, "nightly", 10)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, "nightly", msgs[0].Job)
		assert.Equal(t, "2 timeouts overnight.", msgs[0].Text)
		s, _ := db.Sessions(ctx, JobKey("assistant", "nightly"))
		assert.Equal(t, provider.Sessions{"codex": "t-1"}, s, "the job keeps its own conversation")
	})

	t.Run("Job names the run in the app while the session stays separate", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			sessions["codex"] = "t-2"
			return "codex", provider.Result{Text: "Alert was a false positive."}, nil
		})
		withApp(t, subject, db)
		target := &api.Target{Channel: "app", Bot: "assistant"}

		_, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "investigate", Session: "drive-task-1", Job: "background"}, target)

		require.NoError(t, err)
		msgs, err := db.AppMessages(ctx, "assistant", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, "background", msgs[0].Job)
		s, _ := db.Sessions(ctx, JobKey("assistant", "drive-task-1"))
		assert.Equal(t, provider.Sessions{"codex": "t-2"}, s, "the work keeps its own conversation")
	})

	t.Run("Run without a session joins the thread's conversation", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			sessions["codex"] = "t-2"
			return "codex", provider.Result{Text: "ok"}, nil
		})
		withApp(t, subject, db)

		_, err := subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "hi"}, &api.Target{Channel: "app", Bot: "assistant"})

		require.NoError(t, err)
		s, _ := db.Sessions(ctx, "app:assistant")
		assert.Equal(t, provider.Sessions{"codex": "t-2"}, s)
	})

	t.Run("Send posts to the thread", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, nil)
		withApp(t, subject, db)

		require.NoError(t, subject.Send(ctx, api.Target{Channel: "app", Bot: "support"}, "deploy finished"))

		msgs, err := db.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, "deploy finished", msgs[0].Text)
	})

	t.Run("App off or unknown agent", func(t *testing.T) {
		subject, db := newGateway(t, &sentMessages{}, nil)
		var e *api.Error
		err := subject.Send(ctx, api.Target{Channel: "app", Bot: "assistant"}, "x")
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeBadRequest, e.Code)

		withApp(t, subject, db)
		_, err = subject.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "x"}, &api.Target{Channel: "app", Bot: "ghost"})
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeUnknownAgent, e.Code)
	})
}

func TestGatewayFollowup(t *testing.T) {
	subject := (*Gateway).RunFollowup
	ctx := context.Background()

	t.Run("CheckRunTarget and CheckFollowupTarget validate agent, telegram bot, and app availability", func(t *testing.T) {
		gw, db := newGateway(t, &sentMessages{}, nil)
		var e *api.Error

		require.NoError(t, gw.CheckRunTarget("assistant", api.Target{Channel: "telegram", Bot: "assistant", Chat: 111}))
		require.NoError(t, gw.CheckFollowupTarget("assistant", "telegram:assistant:111"))

		err := gw.CheckFollowupTarget("assistant", "not-an-address")
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeBadRequest, e.Code)

		err = gw.CheckRunTarget("ghost", api.Target{Channel: "telegram", Bot: "assistant", Chat: 111})
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeUnknownAgent, e.Code)

		err = gw.CheckRunTarget("assistant", api.Target{Channel: "telegram", Bot: "ghost", Chat: 111})
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeUnknownBot, e.Code)

		err = gw.CheckRunTarget("assistant", api.Target{Channel: "app", Bot: "assistant"})
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeBadRequest, e.Code)

		withApp(t, gw, db)
		require.NoError(t, gw.CheckRunTarget("assistant", api.Target{Channel: "app", Bot: "assistant"}))
	})

	t.Run("RunFollowup wakes the agent in the destination conversation and honors quiet NO_REPLY", func(t *testing.T) {
		sent := &sentMessages{}
		replies := []string{"NO_REPLY", "CI run 42 passed."}
		i := 0
		gw, db := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			assert.Contains(t, req.Prompt, "[Scheduled follow-up f-1]")
			assert.Contains(t, req.Prompt, "Check CI run 42")
			sessions["claude"] = "k-ci"
			r := replies[i]
			i++
			return "claude", provider.Result{Text: r}, nil
		})
		withApp(t, gw, db)

		f := store.Followup{ID: "f-1", Agent: "assistant", To: "app:assistant", Prompt: "Check CI run 42", Quiet: true}
		require.NoError(t, subject(gw, ctx, f))

		msgs, err := db.AppMessages(ctx, "assistant", 0, 10)
		require.NoError(t, err)
		assert.Empty(t, msgs, "NO_REPLY stays silent in the app thread")

		require.NoError(t, subject(gw, ctx, f))

		msgs, err = db.AppMessages(ctx, "assistant", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, "CI run 42 passed.", msgs[0].Text)
		assert.Empty(t, msgs[0].Job, "follow-up replies appear in the conversation, not hidden in Jobs")
		s, _ := db.Sessions(ctx, "app:assistant")
		assert.Equal(t, provider.Sessions{"claude": "k-ci"}, s)
	})

	t.Run("RunFollowup with named session keeps app reply in conversation", func(t *testing.T) {
		gw, db := newGateway(t, &sentMessages{}, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			return "claude", provider.Result{Text: "Deploy healthy."}, nil
		})
		withApp(t, gw, db)

		f := store.Followup{ID: "f-2", Agent: "assistant", To: "app:assistant", Session: "ci-watch", Prompt: "Check deploy", Quiet: true}
		require.NoError(t, subject(gw, ctx, f))

		msgs, err := db.AppMessages(ctx, "assistant", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, store.BackgroundJob, msgs[0].Job)
		assert.False(t, msgs[0].IsScheduledJob())
	})

	t.Run("RunFollowup delivers to Telegram, rejects invalid targets, and serializes with active chat turns", func(t *testing.T) {
		sent := &sentMessages{}
		firstStarted := make(chan struct{})
		releaseFirst := make(chan struct{})
		var active atomic.Int32
		var overlap atomic.Bool
		var order []string
		var mu sync.Mutex

		gw, _ := newGateway(t, sent, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			if active.Add(1) > 1 {
				overlap.Store(true)
			}
			defer active.Add(-1)
			mu.Lock()
			if strings.Contains(req.Prompt, "live user turn") {
				order = append(order, "live")
				mu.Unlock()
				close(firstStarted)
				<-releaseFirst
				sessions["claude"] = "s-1"
				return "claude", provider.Result{Text: "live reply"}, nil
			}
			order = append(order, "followup")
			assert.Equal(t, "s-1", sessions["claude"], "follow-up sees session saved by live turn")
			mu.Unlock()
			return "claude", provider.Result{Text: "CI passed"}, nil
		})

		var e *api.Error
		err := subject(gw, ctx, store.Followup{ID: "bad", Agent: "assistant", To: "bad-target", Prompt: "x"})
		require.ErrorAs(t, err, &e)
		assert.Equal(t, api.CodeBadRequest, e.Code)

		liveDone := make(chan error, 1)
		go func() {
			_, runErr := gw.Run(ctx, api.RunRequest{Agent: "assistant", Prompt: "live user turn"}, &api.Target{Channel: "telegram", Bot: "assistant", Chat: 111})
			liveDone <- runErr
		}()
		<-firstStarted

		followupDone := make(chan error, 1)
		go func() {
			followupDone <- subject(gw, ctx, store.Followup{ID: "f-tg", Agent: "assistant", To: "telegram:assistant:111", Prompt: "Check CI", Quiet: true})
		}()

		close(releaseFirst)
		require.NoError(t, <-liveDone)
		require.NoError(t, <-followupDone)

		assert.False(t, overlap.Load(), "router must serialize follow-up behind live turn on the same chat")
		assert.Equal(t, []string{"live", "followup"}, order)
		assert.Equal(t, []string{"live reply", "CI passed"}, sent.all())
	})
}

func TestGatewayRunFast(t *testing.T) {
	subject := (*Gateway).Run
	ctx := context.Background()

	newFastGateway := func(t *testing.T, run runFunc) (*Gateway, *store.Store) {
		t.Helper()
		gctx, cancel := context.WithCancel(context.Background())
		db := store.NewTestStore(t)
		agents := map[string]agent.Agent{
			"support": {
				Name:      "support",
				Workspace: "/ws/support",
				Settings: provider.Settings{
					CodexModel:       "gpt-full",
					ClaudeModel:      "opus",
					AntigravityModel: "gemini-pro",
				},
				Drive: agent.DriveSettings{
					Provider: "codex",
					Settings: provider.Settings{
						CodexModel:       "gpt-mini",
						ClaudeModel:      "haiku",
						AntigravityModel: "gemini-flash",
					},
				},
			},
			"sales": {
				Name:      "sales",
				Workspace: "/ws/sales",
				Settings: provider.Settings{
					ClaudeModel: "opus",
				},
			},
		}
		r := router.New(gctx, router.Config{Agents: agents, Store: db, Run: run})
		t.Cleanup(func() { cancel(); r.Wait() })
		return &Gateway{
			Ctx:    gctx,
			Router: r,
			Agents: agents,
		}, db
	}

	t.Run("Fast run applies agent drive provider and model overrides without affecting normal runs", func(t *testing.T) {
		var seen []provider.Request
		gw, _ := newFastGateway(t, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			seen = append(seen, req)
			return "codex", provider.Result{Text: "ok"}, nil
		})

		_, err := subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "quick lookup", Fast: true, Source: "ask"}, nil)
		require.NoError(t, err)
		_, err = subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "deep task", Source: "ask"}, nil)
		require.NoError(t, err)

		require.Len(t, seen, 2)
		assert.Empty(t, seen[0].Provider)
		assert.Equal(t, "codex", seen[0].PreferProvider)
		assert.Equal(t, provider.Settings{
			CodexModel:       "gpt-mini",
			ClaudeModel:      "haiku",
			AntigravityModel: "gemini-flash",
		}, seen[0].Settings)
		assert.Empty(t, seen[1].Provider)
		assert.Empty(t, seen[1].PreferProvider)
		assert.Equal(t, provider.Settings{
			CodexModel:       "gpt-full",
			ClaudeModel:      "opus",
			AntigravityModel: "gemini-pro",
		}, seen[1].Settings)
	})

	t.Run("Fast async handoff applies agent drive overrides", func(t *testing.T) {
		got := make(chan provider.Request, 1)
		gw, db := newFastGateway(t, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			got <- req
			return "codex", provider.Result{Text: "All clear."}, nil
		})
		withApp(t, gw, db)

		res, err := subject(gw, ctx, api.RunRequest{
			Agent:   "support",
			Prompt:  "check open alerts",
			Session: "alerts-check",
			Job:     store.BackgroundJob,
			Async:   true,
			Fast:    true,
			Source:  "handoff",
		}, &api.Target{Channel: "app", Bot: "support"})
		require.NoError(t, err)
		assert.NotEmpty(t, res.TaskID)

		select {
		case req := <-got:
			assert.Equal(t, "codex", req.PreferProvider)
			assert.Equal(t, "gpt-mini", req.Settings.CodexModel)
			assert.Equal(t, "haiku", req.Settings.ClaudeModel)
			assert.Equal(t, "gemini-flash", req.Settings.AntigravityModel)
		case <-time.After(2 * time.Second):
			t.Fatal("fast async handoff did not run")
		}
		require.Eventually(t, func() bool { return gw.Router.Active() == 0 }, 2*time.Second, 5*time.Millisecond)
	})

	t.Run("Fast run without configured drive overrides falls back to agent defaults", func(t *testing.T) {
		var got provider.Request
		gw, _ := newFastGateway(t, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			got = req
			return "claude", provider.Result{Text: "ok"}, nil
		})

		_, err := subject(gw, ctx, api.RunRequest{Agent: "sales", Prompt: "quick question", Fast: true, Source: "ask"}, nil)
		require.NoError(t, err)
		assert.Empty(t, got.Provider)
		assert.Empty(t, got.PreferProvider)
		assert.Equal(t, provider.Settings{ClaudeModel: "opus"}, got.Settings)
	})

	t.Run("Fast run with pinned provider keeps pinned provider and applies fast model overrides", func(t *testing.T) {
		var got provider.Request
		gw, _ := newFastGateway(t, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			got = req
			return "claude", provider.Result{Text: "ok"}, nil
		})

		_, err := subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "quick question", Provider: "claude", Fast: true}, nil)
		require.NoError(t, err)
		assert.Equal(t, "claude", got.Provider)
		assert.Empty(t, got.PreferProvider)
		assert.Equal(t, "haiku", got.Settings.ClaudeModel)
	})

	t.Run("Review runs ignore fast overrides", func(t *testing.T) {
		var got provider.Request
		gw, _ := newFastGateway(t, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			got = req
			return "claude", provider.Result{Text: "looks good"}, nil
		})

		_, err := subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "review diff", Provider: "claude", Fast: true, Source: "review"}, nil)
		require.NoError(t, err)
		assert.Equal(t, "claude", got.Provider)
		assert.Empty(t, got.PreferProvider)
		assert.Equal(t, "opus", got.Settings.ClaudeModel)
		assert.True(t, got.Settings.NoMCP)
	})

	t.Run("Named session keeps continuity across fast and normal turns when using model-only overrides", func(t *testing.T) {
		gctx, cancel := context.WithCancel(context.Background())
		db := store.NewTestStore(t)
		agents := map[string]agent.Agent{
			"support": {
				Name:      "support",
				Workspace: "/ws/support",
				Settings:  provider.Settings{ClaudeModel: "opus"},
				Drive: agent.DriveSettings{
					Settings: provider.Settings{ClaudeModel: "haiku"},
				},
			},
		}
		var seenModels []string
		var seenSessions []string
		r := router.New(gctx, router.Config{
			Agents: agents,
			Store:  db,
			Run: func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
				seenModels = append(seenModels, req.Settings.ClaudeModel)
				seenSessions = append(seenSessions, sessions["claude"])
				if sessions["claude"] == "" {
					sessions["claude"] = "claude-sess-1"
				}
				return "claude", provider.Result{Text: "ok"}, nil
			},
		})
		t.Cleanup(func() { cancel(); r.Wait() })
		gw := &Gateway{Ctx: gctx, Router: r, Agents: agents}

		_, err := subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "turn 1", Session: "case-1", Fast: true, Source: "ask"}, nil)
		require.NoError(t, err)
		_, err = subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "turn 2", Session: "case-1", Source: "ask"}, nil)
		require.NoError(t, err)

		assert.Equal(t, []string{"haiku", "opus"}, seenModels)
		assert.Equal(t, []string{"", "claude-sess-1"}, seenSessions)
	})

	t.Run("Named session keeps separate per-provider histories when fast selects a different provider", func(t *testing.T) {
		var seen []struct {
			prefer      string
			codexSess   string
			claudeSess  string
			codexModel  string
			claudeModel string
		}
		gw, db := newFastGateway(t, func(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
			seen = append(seen, struct {
				prefer      string
				codexSess   string
				claudeSess  string
				codexModel  string
				claudeModel string
			}{
				prefer:      req.PreferProvider,
				codexSess:   sessions["codex"],
				claudeSess:  sessions["claude"],
				codexModel:  req.Settings.CodexModel,
				claudeModel: req.Settings.ClaudeModel,
			})
			if req.PreferProvider == "codex" {
				if sessions["codex"] == "" {
					sessions["codex"] = "codex-sess-1"
				}
				return "codex", provider.Result{Text: "fast reply"}, nil
			}
			if sessions["claude"] == "" {
				sessions["claude"] = "claude-sess-1"
			}
			return "claude", provider.Result{Text: "normal reply"}, nil
		})

		_, err := subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "fast 1", Session: "case-2", Fast: true, Source: "ask"}, nil)
		require.NoError(t, err)
		_, err = subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "normal 1", Session: "case-2", Source: "ask"}, nil)
		require.NoError(t, err)
		_, err = subject(gw, ctx, api.RunRequest{Agent: "support", Prompt: "fast 2", Session: "case-2", Fast: true, Source: "ask"}, nil)
		require.NoError(t, err)

		require.Len(t, seen, 3)
		assert.Equal(t, "codex", seen[0].prefer)
		assert.Equal(t, "", seen[0].codexSess)
		assert.Equal(t, "gpt-mini", seen[0].codexModel)

		assert.Equal(t, "", seen[1].prefer)
		assert.Equal(t, "", seen[1].claudeSess, "different provider starts its own history")
		assert.Equal(t, "opus", seen[1].claudeModel)

		assert.Equal(t, "codex", seen[2].prefer)
		assert.Equal(t, "codex-sess-1", seen[2].codexSess, "returning to fast resumes the fast provider session")
		assert.Equal(t, "gpt-mini", seen[2].codexModel)

		saved, err := db.Sessions(ctx, JobKey("support", "case-2"))
		require.NoError(t, err)
		assert.Equal(t, provider.Sessions{"codex": "codex-sess-1", "claude": "claude-sess-1"}, saved)
	})
}
