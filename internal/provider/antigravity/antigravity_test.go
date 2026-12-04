package antigravity

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kyleparisi/ganclaw/internal/procexec"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestRun(t *testing.T) {
	subject := New
	t.Run("Streams a response and resumes its session", func(t *testing.T) {
		p := subject(Config{Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} }, Exec: procexec.Exec{Start: func(ctx context.Context, cmd procexec.Cmd) (*procexec.Proc, error) {
			assert.Equal(t, "agy", cmd.Bin)
			assert.Contains(t, cmd.Args, "acp")
			inReader, inWriter := io.Pipe()
			outReader, outWriter := io.Pipe()
			go func() {
				defer outWriter.Close()
				dec := json.NewDecoder(inReader)
				enc := json.NewEncoder(outWriter)
				for {
					var m struct {
						ID     int            `json:"id"`
						Method string         `json:"method"`
						Params map[string]any `json:"params"`
					}
					if dec.Decode(&m) != nil {
						return
					}
					result := map[string]any{}
					switch m.Method {
					case "session/resume":
						assert.Equal(t, "session-1", m.Params["sessionId"])
					case "session/prompt":
						_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"update": map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "Hi"}}}})
						_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"update": map[string]any{"sessionUpdate": "tool_call"}}})
						_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"update": map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "Final"}}}})
						result["stopReason"] = "end_turn"
					}
					_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
				}
			}()
			return &procexec.Proc{Stdin: inWriter, Stdout: outReader, Wait: func() error { return nil }}, nil
		}}})
		var text string
		res, err := p.Run(context.Background(), provider.Request{Cwd: t.TempDir(), Prompt: "hello", Session: "session-1", OnDelta: func(s string) { text += s }})
		require.NoError(t, err)
		assert.Equal(t, provider.Result{Session: "session-1", Text: "Final"}, res)
		assert.Equal(t, "Final", text)
	})
	t.Run("Marks an empty response unavailable so the chain falls back", func(t *testing.T) {
		p := subject(Config{Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} }, Exec: procexec.Exec{Start: func(ctx context.Context, cmd procexec.Cmd) (*procexec.Proc, error) {
			inReader, inWriter := io.Pipe()
			outReader, outWriter := io.Pipe()
			go func() {
				defer outWriter.Close()
				dec := json.NewDecoder(inReader)
				enc := json.NewEncoder(outWriter)
				for {
					var m struct {
						ID     int    `json:"id"`
						Method string `json:"method"`
					}
					if dec.Decode(&m) != nil {
						return
					}
					result := map[string]any{}
					switch m.Method {
					case "session/new":
						result["sessionId"] = "session-2"
					case "session/prompt":
						result["stopReason"] = "end_turn"
					}
					_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
				}
			}()
			return &procexec.Proc{Stdin: inWriter, Stdout: outReader, Wait: func() error { return nil }}, nil
		}}})
		_, err := p.Run(context.Background(), provider.Request{Cwd: t.TempDir(), Prompt: "hello"})
		require.ErrorIs(t, err, provider.ErrUnavailable)
	})
	t.Run("Marks a failed start unavailable", func(t *testing.T) {
		p := subject(Config{Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} }, Exec: procexec.Exec{Start: func(context.Context, procexec.Cmd) (*procexec.Proc, error) { return nil, errors.New("missing") }}})
		_, err := p.Run(context.Background(), provider.Request{Cwd: t.TempDir()})
		require.ErrorIs(t, err, provider.ErrUnavailable)
	})

	t.Run("Appends turn lifecycle guidance and honors NoMCP and plan mode", func(t *testing.T) {
		runOnce := func(t *testing.T, settings provider.Settings) (string, []any, string, string, []string) {
			t.Helper()
			var gotPrompt, gotMode, gotDecision string
			var gotServers []any
			var gotArgs []string
			p := subject(Config{
				Mode: "auto",
				MCPServers: []MCPServer{
					{Name: "ganclaw", Command: "/bin/ganclaw", Args: []string{"mcp"}},
				},
				Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} },
				Exec: procexec.Exec{Start: func(ctx context.Context, cmd procexec.Cmd) (*procexec.Proc, error) {
					gotArgs = cmd.Args
					inReader, inWriter := io.Pipe()
					outReader, outWriter := io.Pipe()
					go func() {
						defer outWriter.Close()
						dec := json.NewDecoder(inReader)
						enc := json.NewEncoder(outWriter)
						for {
							var m struct {
								ID     int            `json:"id"`
								Method string         `json:"method"`
								Params map[string]any `json:"params"`
								Result map[string]any `json:"result"`
							}
							if dec.Decode(&m) != nil {
								return
							}
							if m.Method == "" {
								if outcome, ok := m.Result["outcome"].(map[string]any); ok {
									gotDecision, _ = outcome["optionId"].(string)
								}
								continue
							}
							result := map[string]any{}
							switch m.Method {
							case "session/new":
								result["sessionId"] = "session-3"
								gotServers, _ = m.Params["mcpServers"].([]any)
								if meta, ok := m.Params["_meta"].(map[string]any); ok {
									if ag, ok := meta["antigravity"].(map[string]any); ok {
										if sp, ok := ag["systemPrompt"].(map[string]any); ok {
											gotPrompt, _ = sp["append"].(string)
										}
									}
								}
							case "session/set_config_option":
								if m.Params["configId"] == "mode" {
									gotMode, _ = m.Params["value"].(string)
								}
							case "session/prompt":
								_ = enc.Encode(map[string]any{
									"jsonrpc": "2.0",
									"id":      99,
									"method":  "session/request_permission",
									"params": map[string]any{
										"toolCall": map[string]any{"name": "run_command"},
										"options": []any{
											map[string]any{"optionId": "yes", "kind": "allow_once"},
											map[string]any{"optionId": "no", "kind": "reject_once"},
										},
									},
								})
								var resp struct {
									Result map[string]any `json:"result"`
								}
								if dec.Decode(&resp) == nil {
									if outcome, ok := resp.Result["outcome"].(map[string]any); ok {
										gotDecision, _ = outcome["optionId"].(string)
									}
								}
								_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"update": map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "OK"}}}})
								result["stopReason"] = "end_turn"
							}
							_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
						}
					}()
					return &procexec.Proc{Stdin: inWriter, Stdout: outReader, Wait: func() error { return nil }}, nil
				}},
			})
			_, err := p.Run(context.Background(), provider.Request{Cwd: t.TempDir(), Instructions: "Base instructions.", Prompt: "check", Settings: settings})
			require.NoError(t, err)
			return gotPrompt, gotServers, gotMode, gotDecision, gotArgs
		}

		normalPrompt, normalServers, normalMode, normalDecision, normalArgs := runOnce(t, provider.Settings{})
		assert.Contains(t, normalPrompt, "Base instructions.")
		assert.Contains(t, normalPrompt, "Ending your turn")
		assert.Contains(t, normalPrompt, "cross_review")
		assert.Len(t, normalServers, 1)
		assert.Equal(t, "auto", normalMode)
		assert.Equal(t, "yes", normalDecision)
		assert.Contains(t, normalArgs, "--sandbox")

		roPrompt, roServers, roMode, roDecision, roArgs := runOnce(t, provider.Settings{CodexSandbox: "read-only", AntigravityMode: "plan", NoMCP: true})
		assert.Contains(t, roPrompt, "Ending your turn")
		assert.NotContains(t, roPrompt, "cross_review")
		assert.NotContains(t, roPrompt, "MCP server names for this session:")
		assert.Empty(t, roServers)
		assert.Equal(t, "plan", roMode)
		assert.Equal(t, "no", roDecision)
		assert.Contains(t, roArgs, "--sandbox")

		// PermissionMode "plan" alone forces plan mode and denies allowAll while keeping --sandbox.
		_, _, planMode, planDecision, planArgs := runOnce(t, provider.Settings{CodexSandbox: "danger-full-access", PermissionMode: "plan"})
		assert.Equal(t, "plan", planMode)
		assert.Equal(t, "no", planDecision)
		assert.Contains(t, planArgs, "--sandbox")
	})

	t.Run("Returns immediately on clean end_turn and reaps subprocess in background without propagating turn cancel", func(t *testing.T) {
		releaseWait := make(chan struct{})
		stdinClosed := make(chan struct{})
		waitDone := make(chan struct{})
		var waitStarted atomic.Bool
		var procCtx context.Context
		p := subject(Config{
			Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} },
			Exec: procexec.Exec{Start: func(ctx context.Context, cmd procexec.Cmd) (*procexec.Proc, error) {
				procCtx = ctx
				inReader, inWriter, err := os.Pipe()
				require.NoError(t, err)
				outReader, outWriter, err := os.Pipe()
				require.NoError(t, err)
				t.Cleanup(func() { _ = outReader.Close() })
				go func() {
					defer inReader.Close()
					defer outWriter.Close()
					dec := json.NewDecoder(inReader)
					enc := json.NewEncoder(outWriter)
					for {
						var m struct {
							ID     int    `json:"id"`
							Method string `json:"method"`
						}
						if dec.Decode(&m) != nil {
							close(stdinClosed)
							return
						}
						result := map[string]any{}
						switch m.Method {
						case "session/new":
							result["sessionId"] = "session-async"
						case "session/prompt":
							_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"update": map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "Fast reply"}}}})
							result["stopReason"] = "end_turn"
						}
						_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
					}
				}()
				return &procexec.Proc{
					Stdin:  inWriter,
					Stdout: outReader,
					Wait: func() error {
						waitStarted.Store(true)
						<-releaseWait
						close(waitDone)
						return nil
					},
				}, nil
			}},
		})

		turnCtx, cancelTurn := context.WithCancel(context.Background())
		res, err := p.Run(turnCtx, provider.Request{Cwd: t.TempDir(), Prompt: "hello"})
		require.NoError(t, err)
		assert.Equal(t, provider.Result{Session: "session-async", Text: "Fast reply"}, res)

		// Cancelling the turn context after Run returns (as router cleanup does)
		// must not cancel the detached subprocess context while it exits cleanly.
		cancelTurn()
		assert.NoError(t, procCtx.Err())

		// Stdin is closed immediately so the subprocess begins exiting even while Wait is still blocked.
		select {
		case <-stdinClosed:
		case <-time.After(time.Second):
			t.Fatal("expected stdin to be closed immediately after Run")
		}
		select {
		case <-waitDone:
			t.Fatal("Wait should still be blocked until releaseWait closes")
		default:
		}
		assert.NoError(t, procCtx.Err())

		closeDone := make(chan error, 1)
		go func() { closeDone <- p.Close() }()
		close(releaseWait)

		select {
		case err := <-closeDone:
			require.NoError(t, err)
		case <-time.After(time.Second):
			t.Fatal("Close did not finish after subprocess exited")
		}
		assert.True(t, waitStarted.Load())
		assert.ErrorIs(t, procCtx.Err(), context.Canceled)
	})

	t.Run("Kills slow subprocess after reap timeout in background", func(t *testing.T) {
		killed := make(chan struct{})
		p := subject(Config{
			Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} },
			Exec: procexec.Exec{Start: func(ctx context.Context, cmd procexec.Cmd) (*procexec.Proc, error) {
				inReader, inWriter, err := os.Pipe()
				require.NoError(t, err)
				outReader, outWriter, err := os.Pipe()
				require.NoError(t, err)
				t.Cleanup(func() { _ = outReader.Close() })
				go func() {
					defer inReader.Close()
					defer outWriter.Close()
					dec := json.NewDecoder(inReader)
					enc := json.NewEncoder(outWriter)
					for {
						var m struct {
							ID     int    `json:"id"`
							Method string `json:"method"`
						}
						if dec.Decode(&m) != nil {
							return
						}
						result := map[string]any{}
						switch m.Method {
						case "session/new":
							result["sessionId"] = "session-slow"
						case "session/prompt":
							_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"update": map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": "Done"}}}})
							result["stopReason"] = "end_turn"
						}
						_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
					}
				}()
				return &procexec.Proc{
					Stdin:  inWriter,
					Stdout: outReader,
					Wait: func() error {
						<-killed
						return nil
					},
					Kill: func() error {
						close(killed)
						return nil
					},
				}, nil
			}},
		})
		p.reapTimeout = 20 * time.Millisecond

		res, err := p.Run(context.Background(), provider.Request{Cwd: t.TempDir(), Prompt: "hello"})
		require.NoError(t, err)
		assert.Equal(t, "Done", res.Text)
		require.NoError(t, p.Close())

		select {
		case <-killed:
		default:
			t.Fatal("expected slow subprocess to be killed after reapTimeout")
		}
	})

	t.Run("Reaps subprocess synchronously on error", func(t *testing.T) {
		var waited atomic.Bool
		p := subject(Config{
			Environ: func() []string { return []string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin"} },
			Exec: procexec.Exec{Start: func(ctx context.Context, cmd procexec.Cmd) (*procexec.Proc, error) {
				inReader, inWriter, err := os.Pipe()
				require.NoError(t, err)
				outReader, outWriter, err := os.Pipe()
				require.NoError(t, err)
				t.Cleanup(func() { _ = outReader.Close() })
				go func() {
					defer inReader.Close()
					defer outWriter.Close()
					dec := json.NewDecoder(inReader)
					enc := json.NewEncoder(outWriter)
					for {
						var m struct {
							ID     int    `json:"id"`
							Method string `json:"method"`
						}
						if dec.Decode(&m) != nil {
							return
						}
						switch m.Method {
						case "session/new":
							_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": map[string]any{"sessionId": "session-err"}})
						case "session/prompt":
							_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32000, "message": "boom"}})
						default:
							_ = enc.Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": map[string]any{}})
						}
					}
				}()
				return &procexec.Proc{
					Stdin:  inWriter,
					Stdout: outReader,
					Wait: func() error {
						waited.Store(true)
						return nil
					},
				}, nil
			}},
		})

		_, err := p.Run(context.Background(), provider.Request{Cwd: t.TempDir(), Prompt: "hello"})
		require.Error(t, err)
		assert.True(t, waited.Load())
	})
}

func TestPermissionRequests(t *testing.T) {
	subject := (*client).call
	t.Run("Approves only the configured session server", func(t *testing.T) {
		stream := `{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"toolCall":{"name":"mcp_ganclaw_nonce_example_tool"},"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}
{"jsonrpc":"2.0","id":8,"method":"session/request_permission","params":{"toolCall":{"name":"mcp_other_tool"},"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}
{"jsonrpc":"2.0","id":1,"result":{}}`
		var out bytes.Buffer
		c := &client{enc: json.NewEncoder(&out), dec: json.NewDecoder(strings.NewReader(stream)), servers: []MCPServer{{Name: "ganclaw_nonce_example"}}}
		_, err := subject(c, 1, "test", map[string]any{})
		require.NoError(t, err)
		dec := json.NewDecoder(&out)
		var request, allowed, denied map[string]any
		require.NoError(t, dec.Decode(&request))
		require.NoError(t, dec.Decode(&allowed))
		require.NoError(t, dec.Decode(&denied))
		assert.Equal(t, "yes", allowed["result"].(map[string]any)["outcome"].(map[string]any)["optionId"])
		assert.Equal(t, "no", denied["result"].(map[string]any)["outcome"].(map[string]any)["optionId"])
	})
	t.Run("Approves every tool when allowAll is set", func(t *testing.T) {
		stream := `{"jsonrpc":"2.0","id":8,"method":"session/request_permission","params":{"toolCall":{"name":"run_command"},"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}
{"jsonrpc":"2.0","id":1,"result":{}}`
		var out bytes.Buffer
		c := &client{enc: json.NewEncoder(&out), dec: json.NewDecoder(strings.NewReader(stream)), allowAll: true}
		_, err := subject(c, 1, "test", map[string]any{})
		require.NoError(t, err)
		dec := json.NewDecoder(&out)
		var request, allowed map[string]any
		require.NoError(t, dec.Decode(&request))
		require.NoError(t, dec.Decode(&allowed))
		assert.Equal(t, "yes", allowed["result"].(map[string]any)["outcome"].(map[string]any)["optionId"])
	})
}

func TestQuotaNoticeFallsBack(t *testing.T) {
	const notice = "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 81h35m26s."
	const transcript = `{"id":1,"result":{}}
{"id":2,"result":{"sessionId":"s1"}}
{"id":3,"result":{}}
{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"` + notice + `"}}}}
{"id":5,"result":{"stopReason":"end_turn"}}`
	p := New(Config{Exec: procexec.Exec{Start: func(context.Context, procexec.Cmd) (*procexec.Proc, error) {
		input, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
		if err != nil {
			return nil, err
		}
		return &procexec.Proc{Stdin: input, Stdout: strings.NewReader(transcript), Wait: func() error { return nil }}, nil
	}}})
	fallback := &provider.Funcs{ProviderName: "fallback", RunFunc: func(context.Context, provider.Request) (provider.Result, error) {
		return provider.Result{Text: "answer"}, nil
	}}
	chain := &provider.Chain{Providers: []provider.Provider{p, fallback}}
	sessions := provider.Sessions{}
	name, result, err := chain.Run(context.Background(), sessions, provider.Request{Cwd: t.TempDir(), OnDelta: func(s string) {
		t.Errorf("unexpected quota notice streamed: %q", s)
	}})
	require.NoError(t, err)
	assert.Equal(t, "fallback", name)
	assert.Equal(t, "answer", result.Text)
	assert.Equal(t, "s1", sessions["antigravity"])
	assert.WithinDuration(t, time.Now().Add(81*time.Hour+35*time.Minute+26*time.Second), chain.Status(context.Background())[0].CoolingDownUntil, time.Second)
	assert.NoError(t, quotaNoticeError(notice+" Here is how fallback works."))
}
