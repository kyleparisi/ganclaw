package appchannel

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/agent"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// fakeRun answers every turn with reply(req), streaming it in two parts.
type fakeRun struct {
	mu    sync.Mutex
	reqs  []provider.Request
	reply func(provider.Request) string
}

func (f *fakeRun) run(ctx context.Context, sessions provider.Sessions, req provider.Request) (string, provider.Result, error) {
	f.mu.Lock()
	f.reqs = append(f.reqs, req)
	f.mu.Unlock()
	text := f.reply(req)
	if req.OnDelta != nil {
		half := len(text) / 2
		req.OnDelta(text[:half])
		req.OnDelta(text[half:])
	}
	sessions["fake"] = "s1"
	return "fake", provider.Result{Session: "s1", Text: text}, nil
}

func (f *fakeRun) requests() []provider.Request {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]provider.Request{}, f.reqs...)
}

type harness struct {
	t     *testing.T
	ch    *Channel
	run   *fakeRun
	srv   *httptest.Server
	token string
	ws    string
}

func newHarness(t *testing.T, reply func(provider.Request) string) *harness {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	st := store.NewTestStore(t)
	ws := t.TempDir()
	agents := map[string]agent.Agent{"infra": {Name: "infra", Workspace: ws}, "research": {Name: "research", Workspace: t.TempDir()}}
	fr := &fakeRun{reply: reply}
	r := router.New(ctx, router.Config{Agents: agents, Store: st, Run: fr.run, TypingInterval: 10 * time.Millisecond})
	ch := &Channel{Agents: agents, Store: st, Submit: r.Submit, FilesDir: t.TempDir(), StreamInterval: time.Nanosecond}
	require.NoError(t, ch.Start(ctx))
	srv := httptest.NewServer(ch.Handler("test"))
	t.Cleanup(func() {
		srv.Close()
		cancel()
		r.Wait()
	})
	return &harness{t: t, ch: ch, run: fr, srv: srv, ws: ws}
}

func (h *harness) do(method, path string, body any, out any) int {
	h.t.Helper()
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		require.NoError(h.t, err)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, h.srv.URL+path, rd)
	require.NoError(h.t, err)
	if h.token != "" {
		req.Header.Set("Authorization", "Bearer "+h.token)
	}
	resp, err := http.DefaultClient.Do(req)
	require.NoError(h.t, err)
	defer resp.Body.Close()
	if out != nil {
		require.NoError(h.t, json.NewDecoder(resp.Body).Decode(out))
	}
	return resp.StatusCode
}

func (h *harness) pair() {
	h.t.Helper()
	code, _ := h.ch.NewPairCode("test phone")
	var resp pairResponse
	require.Equal(h.t, http.StatusOK, h.do("POST", "/app/v1/pair", map[string]string{"code": code}, &resp))
	require.True(h.t, strings.HasPrefix(resp.Token, "gca_"))
	h.token = resp.Token
}

func TestCommands(t *testing.T) {
	subject := newHarness
	t.Run("Lists router commands for paired devices", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		assert.Equal(t, http.StatusUnauthorized, h.do("GET", "/app/v1/commands", nil, nil))
		h.pair()
		var response struct {
			Commands []struct {
				Name        string `json:"name"`
				Description string `json:"description"`
			} `json:"commands"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/commands", nil, &response))
		require.Len(t, response.Commands, len(router.Commands))
		for i, command := range router.Commands {
			assert.Equal(t, command.Name, response.Commands[i].Name)
			assert.Equal(t, command.Description, response.Commands[i].Description)
		}
	})
}

func TestStopMessageWhileIdle(t *testing.T) {
	subject := newHarness
	t.Run("Does not leave the agent working", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.pair()
		assert.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]string{"text": "/stop"}, nil))
		h.waitDone("infra", 2)
		assert.False(t, h.ch.agentState("infra").Working)
	})
}

func (h *harness) messages(agentName string) []store.AppMessage {
	h.t.Helper()
	var resp struct {
		Messages []store.AppMessage `json:"messages"`
	}
	require.Equal(h.t, http.StatusOK, h.do("GET", "/app/v1/threads/"+agentName+"/messages", nil, &resp))
	return resp.Messages
}

// waitDone polls until the thread's newest message is a finished agent
// reply.
func (h *harness) waitDone(agentName string, n int) []store.AppMessage {
	h.t.Helper()
	var msgs []store.AppMessage
	require.Eventually(h.t, func() bool {
		msgs = h.messages(agentName)
		return len(msgs) >= n && msgs[len(msgs)-1].Role != store.RoleUser && msgs[len(msgs)-1].Status != store.StatusStreaming
	}, 5*time.Second, 10*time.Millisecond)
	return msgs
}

func TestPairing(t *testing.T) {
	h := newHarness(t, func(provider.Request) string { return "hi" })

	assert.Equal(t, http.StatusUnauthorized, h.do("GET", "/app/v1/agents", nil, nil), "no token")
	h.token = "gca_wrong"
	assert.Equal(t, http.StatusUnauthorized, h.do("GET", "/app/v1/agents", nil, nil), "bad token")
	h.token = ""

	code, _ := h.ch.NewPairCode("phone")
	lower := strings.ToLower(strings.ReplaceAll(code, "-", ""))
	var resp pairResponse
	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/pair", map[string]string{"code": lower}, &resp), "codes ignore case and dash")
	assert.Equal(t, "phone", resp.Device.Name)
	assert.Equal(t, http.StatusUnauthorized, h.do("POST", "/app/v1/pair", map[string]string{"code": code}, nil), "codes work once")

	h.token = resp.Token
	assert.Equal(t, http.StatusOK, h.do("GET", "/app/v1/agents", nil, nil))

	devices, err := h.ch.Store.AppDevices(context.Background())
	require.NoError(t, err)
	require.Len(t, devices, 1)
	assert.NotNil(t, devices[0].LastSeen)
}

func TestPairCodeExpires(t *testing.T) {
	h := newHarness(t, func(provider.Request) string { return "hi" })
	now := time.Now()
	h.ch.Now = func() time.Time { return now }
	code, _ := h.ch.NewPairCode("phone")
	now = now.Add(11 * time.Minute)
	assert.Equal(t, http.StatusUnauthorized, h.do("POST", "/app/v1/pair", map[string]string{"code": code}, nil))
}

func TestSendAndReplyWithButtons(t *testing.T) {
	h := newHarness(t, func(req provider.Request) string {
		return "Drafted a fix.\nBUTTONS: Approve | Not now"
	})
	h.pair()

	var sent struct {
		Message store.AppMessage `json:"message"`
	}
	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]string{"text": "What broke?"}, &sent))
	assert.Equal(t, store.RoleUser, sent.Message.Role)

	msgs := h.waitDone("infra", 2)
	reply := msgs[1]
	assert.Equal(t, "Drafted a fix.", reply.Text)
	assert.Equal(t, []string{"Approve", "Not now"}, reply.Actions)
	assert.Equal(t, store.StatusDone, reply.Status)

	var agents struct {
		Agents []AgentSummary `json:"agents"`
	}
	h.do("GET", "/app/v1/agents", nil, &agents)
	require.Len(t, agents.Agents, 2)
	assert.Equal(t, "infra", agents.Agents[0].Name)
	assert.True(t, agents.Agents[0].NeedsYou)
	assert.False(t, agents.Agents[0].State.Working)
	assert.Nil(t, agents.Agents[1].Last, "research has no messages")

	// Tapping a button answers the message and quotes it to the agent.
	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "Approve", "reply_to": reply.ID}, nil))
	msgs = h.waitDone("infra", 4)
	assert.Equal(t, "Approve", msgs[1].Answer)
	reqs := h.run.requests()
	require.Len(t, reqs, 2)
	assert.Contains(t, reqs[1].Prompt, "[Replying to your earlier message:]\n> Drafted a fix.")
	assert.True(t, strings.HasSuffix(reqs[1].Prompt, "Approve"))
}

func TestVoiceMessage(t *testing.T) {
	h := newHarness(t, func(provider.Request) string { return "Yes, it's live." })
	h.pair()
	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "Did the fix ship?", "voice": true}, nil))
	msgs := h.waitDone("infra", 2)
	assert.Equal(t, "Did the fix ship?", msgs[0].Text, "stored text has no instructions")
	reqs := h.run.requests()
	require.Len(t, reqs, 1)
	assert.True(t, strings.HasPrefix(reqs[0].Prompt, VoicePrefix))
	assert.Contains(t, reqs[0].Prompt, `to "app:infra"`)
	assert.Contains(t, reqs[0].Prompt, "unique nonempty session")
	assert.True(t, strings.HasSuffix(reqs[0].Prompt, "Did the fix ship?"))
}

func TestUnknownAgentAndBadRequests(t *testing.T) {
	h := newHarness(t, func(provider.Request) string { return "hi" })
	h.pair()
	assert.Equal(t, http.StatusNotFound, h.do("GET", "/app/v1/threads/nobody/messages", nil, nil))
	assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/threads/infra/messages", map[string]string{"text": "  "}, nil))
	assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "x", "file_ids": []string{"nope"}}, nil))
	assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "x", "bogus": 1}, nil))
}

func TestUploadAttachAndDownload(t *testing.T) {
	h := newHarness(t, func(req provider.Request) string { return "got it" })
	h.pair()

	req, _ := http.NewRequest("POST", h.srv.URL+"/app/v1/threads/infra/files?name=worker.log", strings.NewReader("ERR consumer timeout\n"))
	req.Header.Set("Authorization", "Bearer "+h.token)
	req.Header.Set("Content-Type", "text/plain")
	resp, err := http.DefaultClient.Do(req)
	require.NoError(t, err)
	var up struct {
		File store.AppFile `json:"file"`
	}
	require.NoError(t, json.NewDecoder(resp.Body).Decode(&up))
	resp.Body.Close()
	assert.Equal(t, "worker.log", up.File.Name)
	assert.EqualValues(t, 21, up.File.Size)

	// A file from one thread can't be sent in another.
	assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/threads/research/messages", map[string]any{"file_ids": []string{up.File.ID}}, nil))

	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "look", "file_ids": []string{up.File.ID}}, nil))
	msgs := h.waitDone("infra", 2)
	require.Len(t, msgs[0].Files, 1)
	reqs := h.run.requests()
	require.Len(t, reqs, 1)
	require.Len(t, reqs[0].Attachments, 1)
	assert.Equal(t, provider.KindFile, reqs[0].Attachments[0].Kind)
	data, err := os.ReadFile(reqs[0].Attachments[0].Path)
	require.NoError(t, err)
	assert.Equal(t, "ERR consumer timeout\n", string(data))

	req, _ = http.NewRequest("GET", h.srv.URL+"/app/v1/files/"+up.File.ID, nil)
	req.Header.Set("Authorization", "Bearer "+h.token)
	resp, err = http.DefaultClient.Do(req)
	require.NoError(t, err)
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	assert.Equal(t, "ERR consumer timeout\n", string(body))
	assert.Equal(t, "text/plain", resp.Header.Get("Content-Type"))
}

func TestAgentSendsFile(t *testing.T) {
	var path string
	h := newHarness(t, func(req provider.Request) string { return "Here it is.\nMEDIA: " + path })
	path = h.ws + "/fix.diff"
	require.NoError(t, os.WriteFile(path, []byte("diff --git"), 0o600))
	h.pair()

	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]string{"text": "diff?"}, nil))
	var msgs []store.AppMessage
	require.Eventually(t, func() bool {
		msgs = h.messages("infra")
		return len(msgs) == 2 && len(msgs[1].Files) == 1
	}, 5*time.Second, 10*time.Millisecond)
	assert.Equal(t, "Here it is.", msgs[1].Text)
	assert.Equal(t, "fix.diff", msgs[1].Files[0].Name)
}

func TestEventsStream(t *testing.T) {
	release := make(chan struct{})
	h := newHarness(t, func(req provider.Request) string {
		<-release
		return "The queue consumer times out."
	})
	h.pair()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, strings.Replace(h.srv.URL, "http", "ws", 1)+"/app/v1/events", &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": {"Bearer " + h.token}},
	})
	require.NoError(t, err)
	defer conn.CloseNow()

	next := func() Event {
		t.Helper()
		_, data, err := conn.Read(ctx)
		require.NoError(t, err)
		var e Event
		require.NoError(t, json.Unmarshal(data, &e))
		return e
	}
	assert.Equal(t, "hello", next().Type)

	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]string{"text": "what broke?"}, nil))
	close(release)

	var sawUser, sawWorking, sawDelta, sawDone, sawIdle bool
	for !(sawDone && sawIdle) {
		e := next()
		switch {
		case e.Type == "message" && e.Message.Role == store.RoleUser:
			sawUser = true
		case e.Type == "agent" && e.State.Working:
			sawWorking = true
		case e.Type == "agent" && !e.State.Working:
			sawIdle = true
		case e.Type == "delta":
			sawDelta = true
			assert.Equal(t, "infra", e.Thread)
		case e.Type == "message" && e.Message.Status == store.StatusDone:
			sawDone = true
			assert.Equal(t, "The queue consumer times out.", e.Message.Text)
		}
	}
	assert.True(t, sawUser && sawWorking && sawDelta)

	assert.Equal(t, http.StatusUnauthorized, func() int {
		_, resp, _ := websocket.Dial(ctx, strings.Replace(h.srv.URL, "http", "ws", 1)+"/app/v1/events", nil)
		return resp.StatusCode
	}(), "events need a token too")
}

func TestJobsAndPost(t *testing.T) {
	h := newHarness(t, func(req provider.Request) string { return "2 consumer timeouts overnight." })
	h.pair()
	ctx := context.Background()

	// A scheduled run delivered to the app, as `ganclaw run --to app:infra
	// --session nightly` does through the gateway.
	done := make(chan struct{})
	m := h.ch.Message("infra", "check the logs", "nightly")
	m.OnDone = func(router.TurnResult) { close(done) }
	require.True(t, h.ch.Submit(m))
	<-done

	_, err := h.ch.Post(ctx, "infra", store.RoleAgent, "Plain notice", "")
	require.NoError(t, err)
	_, err = h.ch.Post(ctx, "nobody", store.RoleAgent, "x", "")
	assert.Error(t, err)

	var jobs struct {
		Jobs []JobSummary `json:"jobs"`
	}
	require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/jobs", nil, &jobs))
	require.Len(t, jobs.Jobs, 1)
	assert.Equal(t, "nightly", jobs.Jobs[0].Name)
	assert.Equal(t, "infra", jobs.Jobs[0].Agent)
	assert.Equal(t, 1, jobs.Jobs[0].Runs)
	assert.Equal(t, "2 consumer timeouts overnight.", jobs.Jobs[0].LastRun.Text)

	var runs struct {
		Runs []store.AppMessage `json:"runs"`
	}
	require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/jobs/nightly/runs", nil, &runs))
	assert.Len(t, runs.Runs, 1)

	msgs := h.messages("infra")
	require.Len(t, msgs, 1)
	assert.Equal(t, "Plain notice", msgs[0].Text)
}

func TestStopWhenIdle(t *testing.T) {
	h := newHarness(t, func(req provider.Request) string { return "hi" })
	h.pair()
	require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/stop", nil, nil))
	require.Eventually(t, func() bool {
		msgs := h.messages("infra")
		return len(msgs) == 1 && msgs[0].Text == "Nothing is running." && msgs[0].Role == store.RoleSystem
	}, 5*time.Second, 10*time.Millisecond)
}

func TestInterruptedRepliesAreFailedOnStart(t *testing.T) {
	st := store.NewTestStore(t)
	ctx := context.Background()
	m, err := st.AddAppMessage(ctx, store.AppMessage{Thread: "infra", Role: store.RoleAgent, Status: store.StatusStreaming, Text: "half"})
	require.NoError(t, err)
	ch := &Channel{Store: st, FilesDir: t.TempDir()}
	require.NoError(t, ch.Start(ctx))
	got, err := st.AppMessage(ctx, m.ID)
	require.NoError(t, err)
	assert.Equal(t, store.StatusError, got.Status)
	assert.Contains(t, got.Text, "half")
	assert.Contains(t, got.Text, "Interrupted")
}

func TestExtractButtons(t *testing.T) {
	for _, tc := range []struct {
		in, text string
		labels   []string
	}{
		{"plain", "plain", []string{}},
		{"Ship it?\nBUTTONS: Yes | No", "Ship it?", []string{"Yes", "No"}},
		{"Pick\nBUTTONS: `A` | **B** |  | C | D | E", "Pick", []string{"A", "B", "C", "D"}},
		{"```\nBUTTONS: in code\n```", "```\nBUTTONS: in code\n```", []string{}},
		{"BUTTONS: old\ntext\nBUTTONS: new", "BUTTONS: old\ntext", []string{"new"}},
	} {
		text, labels := ExtractButtons(tc.in)
		assert.Equal(t, tc.text, text, tc.in)
		assert.Equal(t, tc.labels, labels, tc.in)
	}
}

func TestDriveDelegationPolicy(t *testing.T) {
	subject := newHarness
	t.Run("Full answers still receive the drive work policy", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "Queued." })
		h.pair()
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "Investigate the alert", "drive_mode": true}, nil))
		msgs := h.waitDone("infra", 2)
		assert.Equal(t, "Investigate the alert", msgs[0].Text)
		reqs := h.run.requests()
		require.Len(t, reqs, 1)
		assert.Contains(t, reqs[0].Prompt, "quick read-only lookups")
		assert.Contains(t, reqs[0].Prompt, "delegate it to a background agent")
		assert.Contains(t, reqs[0].Prompt, `to "app:infra"`)
		assert.Contains(t, reqs[0].Prompt, "fast=true")
		assert.NotContains(t, reqs[0].Prompt, VoicePrefix)
	})
	t.Run("Ordinary typed messages do not receive the drive policy", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "Done." })
		h.pair()
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/messages", map[string]any{"text": "Investigate the alert"}, nil))
		h.waitDone("infra", 2)
		reqs := h.run.requests()
		require.Len(t, reqs, 1)
		assert.NotContains(t, reqs[0].Prompt, "Drive mode:")
	})
}

func TestBackgroundWorkIsNotAJob(t *testing.T) {
	h := newHarness(t, func(provider.Request) string { return "unused" })
	h.pair()
	ctx := context.Background()
	_, err := h.ch.Post(ctx, "infra", store.RoleAgent, "Alert was a false positive.", backgroundJob)
	require.NoError(t, err)
	_, err = h.ch.Post(ctx, "infra", store.RoleAgent, "All checks passed.", "daily-check")
	require.NoError(t, err)

	var jobs struct {
		Jobs []JobSummary `json:"jobs"`
	}
	require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/jobs", nil, &jobs))
	require.Len(t, jobs.Jobs, 1, "handed-off work is listed under Tasks, not Jobs")
	assert.Equal(t, "daily-check", jobs.Jobs[0].Name)
}

func TestJobEvents(t *testing.T) {
	subject := (*Channel).PostMessage
	t.Run("Job failures publish a Jobs event without a conversation or read event", func(t *testing.T) {
		h := newHarness(t, func(provider.Request) string { return "Reply" })
		pushed := make(chan store.AppMessage, 2)
		h.ch.Push = func(_ context.Context, _ store.AppPush, m store.AppMessage) (bool, error) {
			pushed <- m
			return false, nil
		}
		require.NoError(t, h.ch.Store.AddAppDevice(context.Background(), "a", "phone", "token"))
		require.NoError(t, h.ch.Store.SetAppPush(context.Background(), "a", "apns", "1"))
		sub := h.ch.hub.subscribe()
		defer h.ch.hub.unsubscribe(sub)
		m, err := subject(h.ch, context.Background(), store.AppMessage{Thread: "infra", Role: store.RoleAgent, Job: "daily", Text: "Failed", Status: store.StatusError})
		require.NoError(t, err)
		select {
		case e := <-sub.ch:
			assert.Equal(t, "job", e.Type)
			require.NotNil(t, e.Message)
			assert.Equal(t, m.ID, e.Message.ID)
		default:
			t.Fatal("missing Jobs event")
		}
		select {
		case e := <-sub.ch:
			t.Fatalf("unexpected inbox event: %s", e.Type)
		default:
		}
		select {
		case got := <-pushed:
			assert.Equal(t, m.ID, got.ID, "a failed run still alerts the phone")
		case <-time.After(time.Second):
			t.Fatal("no push for a failed job run")
		}
		_, err = subject(h.ch, context.Background(), store.AppMessage{Thread: "infra", Role: store.RoleAgent, Job: "daily", Text: "All clear"})
		require.NoError(t, err)
		select {
		case got := <-pushed:
			t.Fatalf("routine job report pushed: %q", got.Text)
		case <-time.After(100 * time.Millisecond):
		}
	})
}

func TestStartRestoresPendingInbox(t *testing.T) {
	subject := (*Channel).Start
	ctx := context.Background()
	db := store.NewTestStore(t)
	message, err := db.AddAppInboxMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleUser, Text: "hello"}, "the full prompt", nil, false)
	require.NoError(t, err)
	var submitted []router.Message
	ch := &Channel{Store: db, FilesDir: t.TempDir(), Submit: func(m router.Message) bool {
		submitted = append(submitted, m)
		return true
	}}
	require.NoError(t, subject(ch, ctx))
	require.Len(t, submitted, 1)
	assert.Equal(t, "the full prompt", submitted[0].Text)
	assert.Equal(t, []int64{message.ID}, submitted[0].AppInboxIDs)
	assert.True(t, submitted[0].Batch)
	assert.Empty(t, submitted[0].PreferProvider)
	assert.Zero(t, submitted[0].Settings)
}

func TestStartRecoversInboxProblems(t *testing.T) {
	subject := (*Channel).Start
	t.Run("A missing attachment does not prevent startup", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		_, err := db.AddAppInboxMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleUser, Text: "hello"}, "hello", []string{"missing"}, false)
		require.NoError(t, err)
		var submitted router.Message
		ch := &Channel{Store: db, FilesDir: t.TempDir(), Submit: func(m router.Message) bool { submitted = m; return true }}
		require.NoError(t, subject(ch, ctx))
		assert.Contains(t, submitted.Text, "attachment for this message could not be restored")
	})
	t.Run("A full queue is retried without blocking startup", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		db := store.NewTestStore(t)
		_, err := db.AddAppInboxMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleUser, Text: "hello"}, "hello", nil, false)
		require.NoError(t, err)
		accepted := make(chan struct{})
		var calls atomic.Int32
		ch := &Channel{Store: db, FilesDir: t.TempDir(), Submit: func(m router.Message) bool {
			if calls.Add(1) == 1 {
				return false
			}
			close(accepted)
			return true
		}}
		require.NoError(t, subject(ch, ctx))
		select {
		case <-accepted:
		case <-time.After(3 * time.Second):
			t.Fatal("message was not retried")
		}
	})
	t.Run("Restored drive-mode messages retain drive overrides", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		_, err := db.AddAppInboxMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleUser, Text: "driving"}, "drive prompt", nil, true)
		require.NoError(t, err)
		var submitted router.Message
		ch := &Channel{
			Agents: map[string]agent.Agent{
				"support": {
					Name: "support",
					Drive: agent.DriveSettings{
						Provider: "claude",
						Settings: provider.Settings{ClaudeModel: "haiku", CodexModel: "gpt-5.4-mini"},
					},
				},
			},
			Store:    db,
			FilesDir: t.TempDir(),
			Submit:   func(m router.Message) bool { submitted = m; return true },
		}
		require.NoError(t, subject(ch, ctx))
		assert.Equal(t, "claude", submitted.PreferProvider)
		assert.Equal(t, provider.Settings{ClaudeModel: "haiku", CodexModel: "gpt-5.4-mini"}, submitted.Settings)
	})
	t.Run("Restored drive-mode message for a removed agent leaves overrides empty", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		_, err := db.AddAppInboxMessage(ctx, store.AppMessage{Thread: "retired", Role: store.RoleUser, Text: "driving"}, "drive prompt", nil, true)
		require.NoError(t, err)
		var submitted router.Message
		ch := &Channel{
			Agents:   map[string]agent.Agent{"support": {Name: "support"}},
			Store:    db,
			FilesDir: t.TempDir(),
			Submit:   func(m router.Message) bool { submitted = m; return true },
		}
		require.NoError(t, subject(ch, ctx))
		assert.Empty(t, submitted.PreferProvider)
		assert.Zero(t, submitted.Settings)
	})
}

func TestDriveModeModelOverrides(t *testing.T) {
	newDriveHarness := func(t *testing.T) *harness {
		t.Helper()
		ctx, cancel := context.WithCancel(context.Background())
		st := store.NewTestStore(t)
		agents := map[string]agent.Agent{
			"support": {
				Name:      "support",
				Workspace: t.TempDir(),
				Settings: provider.Settings{
					CodexModel:     "gpt-5.4",
					CodexSandbox:   "workspace-write",
					ClaudeModel:    "opus",
					PermissionMode: "acceptEdits",
				},
				Drive: agent.DriveSettings{
					Provider: "claude",
					Settings: provider.Settings{
						ClaudeModel: "haiku",
						CodexModel:  "gpt-5.4-mini",
					},
				},
			},
		}
		fr := &fakeRun{reply: func(provider.Request) string { return "ok" }}
		r := router.New(ctx, router.Config{Agents: agents, Store: st, Run: fr.run, TypingInterval: 10 * time.Millisecond})
		ch := &Channel{Agents: agents, Store: st, Submit: r.Submit, FilesDir: t.TempDir(), StreamInterval: time.Nanosecond}
		require.NoError(t, ch.Start(ctx))
		srv := httptest.NewServer(ch.Handler("test"))
		t.Cleanup(func() {
			srv.Close()
			cancel()
			r.Wait()
		})
		h := &harness{t: t, ch: ch, run: fr, srv: srv}
		h.pair()
		return h
	}

	subject := newDriveHarness

	t.Run("drive_mode request applies preferred provider and drive models", func(t *testing.T) {
		h := subject(t)
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/support/messages", map[string]any{"text": "Status?", "drive_mode": true}, nil))
		h.waitDone("support", 2)

		reqs := h.run.requests()
		require.Len(t, reqs, 1)
		assert.Equal(t, "claude", reqs[0].PreferProvider)
		assert.Empty(t, reqs[0].Provider)
		assert.Equal(t, provider.Settings{
			CodexModel:     "gpt-5.4-mini",
			CodexSandbox:   "workspace-write",
			ClaudeModel:    "haiku",
			PermissionMode: "acceptEdits",
		}, reqs[0].Settings)
	})

	t.Run("voice request applies preferred provider and drive models", func(t *testing.T) {
		h := subject(t)
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/support/messages", map[string]any{"text": "Quick check", "voice": true}, nil))
		h.waitDone("support", 2)

		reqs := h.run.requests()
		require.Len(t, reqs, 1)
		assert.Equal(t, "claude", reqs[0].PreferProvider)
		assert.Equal(t, "haiku", reqs[0].Settings.ClaudeModel)
		assert.Equal(t, "gpt-5.4-mini", reqs[0].Settings.CodexModel)
	})

	t.Run("Regular typed messages and background turns keep normal agent settings", func(t *testing.T) {
		h := subject(t)

		// First a drive-mode turn.
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/support/messages", map[string]any{"text": "In car", "drive_mode": true}, nil))
		h.waitDone("support", 2)

		// Then a regular typed turn on the same thread.
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/support/messages", map[string]any{"text": "At desk"}, nil))
		h.waitDone("support", 4)

		// Then a background turn via Channel.Message (as used by hand_off / jobs).
		done := make(chan struct{})
		bg := h.ch.Message("support", "Run deep analysis", backgroundJob)
		bg.ChatKey = "job:support:task-1"
		bg.OnDone = func(router.TurnResult) { close(done) }
		require.True(t, h.ch.Submit(bg))
		<-done

		reqs := h.run.requests()
		require.Len(t, reqs, 3)

		assert.Equal(t, "claude", reqs[0].PreferProvider)
		assert.Equal(t, "haiku", reqs[0].Settings.ClaudeModel)

		assert.Empty(t, reqs[1].PreferProvider)
		assert.Equal(t, "gpt-5.4", reqs[1].Settings.CodexModel)
		assert.Equal(t, "opus", reqs[1].Settings.ClaudeModel)

		assert.Empty(t, reqs[2].PreferProvider)
		assert.Equal(t, "gpt-5.4", reqs[2].Settings.CodexModel)
		assert.Equal(t, "opus", reqs[2].Settings.ClaudeModel)
	})
}

func TestStartRecordsRestartNotices(t *testing.T) {
	subject := (*Channel).Start

	t.Run("Marks only configured agents with saved sessions", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		_, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleAgent, Text: "Ready"})
		require.NoError(t, err)
		require.NoError(t, db.SaveSessions(ctx, ChatKey("support"), provider.Sessions{"codex": "s-1"}))

		_, err = db.AddAppMessage(ctx, store.AppMessage{Thread: "sales", Role: store.RoleAgent, Text: "Hi"})
		require.NoError(t, err)
		require.NoError(t, db.SaveSessions(ctx, ChatKey("retired"), provider.Sessions{"codex": "s-old"}))

		ch := &Channel{
			Agents: map[string]agent.Agent{
				"support": {Name: "support", Workspace: t.TempDir()},
				"sales":   {Name: "sales", Workspace: t.TempDir()},
			},
			Store:    db,
			FilesDir: t.TempDir(),
		}
		require.NoError(t, subject(ch, ctx))

		supportMsgs, err := db.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, supportMsgs, 2)
		assert.Equal(t, store.RoleSystem, supportMsgs[1].Role)
		assert.Equal(t, RestartNoticeText, supportMsgs[1].Text)
		assert.True(t, supportMsgs[1].Quiet)

		salesMsgs, err := db.AppMessages(ctx, "sales", 0, 10)
		require.NoError(t, err)
		require.Len(t, salesMsgs, 1, "agent without a saved session gets no restart notice")

		retiredMsgs, err := db.AppMessages(ctx, "retired", 0, 10)
		require.NoError(t, err)
		assert.Empty(t, retiredMsgs, "unconfigured agent gets no restart notice")
	})

	t.Run("Consecutive restarts refresh the existing notice instead of stacking", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		_, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleAgent, Text: "Ready"})
		require.NoError(t, err)
		require.NoError(t, db.SaveSessions(ctx, ChatKey("support"), provider.Sessions{"codex": "s-1"}))

		ch := &Channel{
			Agents:   map[string]agent.Agent{"support": {Name: "support", Workspace: t.TempDir()}},
			Store:    db,
			FilesDir: t.TempDir(),
		}
		require.NoError(t, subject(ch, ctx))
		require.NoError(t, subject(ch, ctx))

		supportMsgs, err := db.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, supportMsgs, 2)
		assert.Equal(t, RestartNoticeText, supportMsgs[1].Text)
	})

	t.Run("Preserves inbox preview, unread count, and needs-you state", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		supportMsg, err := db.AddAppMessage(ctx, store.AppMessage{
			Thread:  "support",
			Role:    store.RoleAgent,
			Text:    "Ready to deploy?",
			Actions: []string{"Yes", "No"},
		})
		require.NoError(t, err)
		require.NoError(t, db.MarkAppRead(ctx, "support", supportMsg.ID))
		require.NoError(t, db.SaveSessions(ctx, ChatKey("support"), provider.Sessions{"codex": "s-1"}))
		require.NoError(t, db.AddAppDevice(ctx, "d1", "phone", "token"))

		ch := &Channel{
			Agents:   map[string]agent.Agent{"support": {Name: "support", Workspace: t.TempDir()}},
			Store:    db,
			FilesDir: t.TempDir(),
		}
		require.NoError(t, subject(ch, ctx))

		srv := httptest.NewServer(ch.Handler("test"))
		defer srv.Close()
		req, err := http.NewRequest("GET", srv.URL+"/app/v1/agents", nil)
		require.NoError(t, err)
		req.Header.Set("Authorization", "Bearer token")
		resp, err := http.DefaultClient.Do(req)
		require.NoError(t, err)
		defer resp.Body.Close()
		require.Equal(t, http.StatusOK, resp.StatusCode)
		var inbox struct {
			Agents []AgentSummary `json:"agents"`
		}
		require.NoError(t, json.NewDecoder(resp.Body).Decode(&inbox))
		require.Len(t, inbox.Agents, 1)
		require.NotNil(t, inbox.Agents[0].Last)
		assert.Equal(t, supportMsg.ID, inbox.Agents[0].Last.ID)
		assert.Zero(t, inbox.Agents[0].UnreadCount)
		assert.True(t, inbox.Agents[0].NeedsYou)
	})

	t.Run("Skips threads whose sessions were cleared with /new", func(t *testing.T) {
		ctx := context.Background()
		db := store.NewTestStore(t)
		require.NoError(t, db.SaveSessions(ctx, ChatKey("support"), provider.Sessions{"codex": "s-1"}))
		require.NoError(t, db.ResetSessions(ctx, ChatKey("support")))
		_, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleSystem, Text: "Started a new conversation."})
		require.NoError(t, err)

		ch := &Channel{
			Agents:   map[string]agent.Agent{"support": {Name: "support", Workspace: t.TempDir()}},
			Store:    db,
			FilesDir: t.TempDir(),
		}
		require.NoError(t, subject(ch, ctx))

		supportMsgs, err := db.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, supportMsgs, 1)
		assert.Equal(t, "Started a new conversation.", supportMsgs[0].Text)
	})
}

func TestQuietPostMessage(t *testing.T) {
	subject := (*Channel).PostMessage

	t.Run("Publishes the message without a read event or push notification", func(t *testing.T) {
		h := newHarness(t, func(provider.Request) string { return "ok" })
		ctx := context.Background()
		pushed := make(chan store.AppMessage, 1)
		h.ch.Push = func(_ context.Context, _ store.AppPush, m store.AppMessage) (bool, error) {
			pushed <- m
			return false, nil
		}
		require.NoError(t, h.ch.Store.AddAppDevice(ctx, "d1", "phone", "token"))
		require.NoError(t, h.ch.Store.SetAppPush(ctx, "d1", "apns", "1"))
		sub := h.ch.hub.subscribe()
		defer h.ch.hub.unsubscribe(sub)

		m, err := subject(h.ch, ctx, store.AppMessage{
			Thread: "infra",
			Role:   store.RoleAgent,
			Text:   "Quiet notice",
			Quiet:  true,
		})
		require.NoError(t, err)

		select {
		case e := <-sub.ch:
			assert.Equal(t, "message", e.Type)
			require.NotNil(t, e.Message)
			assert.Equal(t, m.ID, e.Message.ID)
		default:
			t.Fatal("missing message event")
		}
		select {
		case e := <-sub.ch:
			t.Fatalf("unexpected follow-up event: %s", e.Type)
		default:
		}
		select {
		case got := <-pushed:
			t.Fatalf("quiet message sent push: %q", got.Text)
		case <-time.After(100 * time.Millisecond):
		}
	})
}

func TestWarmEndpoint(t *testing.T) {
	subject := newHarness

	t.Run("Forwards drive_mode overrides to Channel.Warm", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		a := h.ch.Agents["infra"]
		a.Drive = agent.DriveSettings{
			Provider: "codex",
			Settings: provider.Settings{CodexModel: "gpt-fast"},
		}
		h.ch.Agents["infra"] = a
		var got []router.WarmRequest
		h.ch.Warm = func(req router.WarmRequest) bool {
			got = append(got, req)
			return true
		}
		h.pair()

		var resp struct {
			OK bool `json:"ok"`
		}
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/warm", map[string]any{"drive_mode": true}, &resp))
		assert.True(t, resp.OK)
		require.Len(t, got, 1)
		assert.Equal(t, ChatKey("infra"), got[0].ChatKey)
		assert.Equal(t, "infra", got[0].Agent)
		assert.Equal(t, "codex", got[0].PreferProvider)
		assert.Equal(t, "gpt-fast", got[0].Settings.CodexModel)

		// Empty body warms without drive overrides.
		require.Equal(t, http.StatusOK, h.do("POST", "/app/v1/threads/infra/warm", nil, &resp))
		assert.True(t, resp.OK)
		require.Len(t, got, 2)
		assert.Empty(t, got[1].PreferProvider)
		assert.Empty(t, got[1].Settings.CodexModel)
	})

	t.Run("Rejects unknown agents and unknown JSON fields", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.Warm = func(router.WarmRequest) bool {
			t.Fatal("Warm should not be called for invalid requests")
			return true
		}
		h.pair()

		assert.Equal(t, http.StatusNotFound, h.do("POST", "/app/v1/threads/missing/warm", map[string]any{"drive_mode": true}, nil))
		assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/threads/infra/warm", map[string]any{"extra": true}, nil))
	})
}
