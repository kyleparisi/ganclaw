package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/agent"
	"github.com/kyleparisi/ganclaw/internal/config"
	"github.com/kyleparisi/ganclaw/internal/logx"
	"github.com/kyleparisi/ganclaw/internal/provider"
)

func TestAppStartup(t *testing.T) {
	t.Run("Answers 503 starting until Ready", func(t *testing.T) {
		subject := &appStartup{}
		rec := httptest.NewRecorder()

		subject.ServeHTTP(rec, httptest.NewRequest("GET", "/app/v1/health", nil))

		assert.Equal(t, http.StatusServiceUnavailable, rec.Code)
		assert.Equal(t, "5", rec.Header().Get("Retry-After"))
		assert.Equal(t, "application/json", rec.Header().Get("Content-Type"))
		var body struct {
			OK    bool `json:"ok"`
			Error struct {
				Code    string `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &body), "the apps decode this shape for their error message")
		assert.False(t, body.OK)
		assert.Equal(t, "starting", body.Error.Code)
		assert.Contains(t, body.Error.Message, "starting up")
	})

	t.Run("Ready hands later requests to the real handler", func(t *testing.T) {
		subject := &appStartup{}
		var gotPath string
		subject.Ready(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			gotPath = r.URL.Path
			w.WriteHeader(http.StatusTeapot)
		}))
		rec := httptest.NewRecorder()

		subject.ServeHTTP(rec, httptest.NewRequest("GET", "/app/v1/me", nil))

		assert.Equal(t, http.StatusTeapot, rec.Code)
		assert.Equal(t, "/app/v1/me", gotPath)
	})
}

func TestCmdServe(t *testing.T) {
	subject := cmdServe

	t.Run("Reports TLS failure during provider startup", func(t *testing.T) {
		dir := t.TempDir()
		bin := filepath.Join(dir, "codex")
		require.NoError(t, os.WriteFile(bin, []byte("#!/bin/sh\nexec cat >/dev/null\n"), 0o700))
		cert := filepath.Join(dir, "missing-cert")
		cfg := filepath.Join(dir, "ganclaw.toml")
		data := "state_dir = " + strconv.Quote(dir) + "\nproviders = [\"codex\"]\n" +
			"[codex]\nbin = " + strconv.Quote(bin) + "\n" +
			"[app]\nlisten = \"127.0.0.1:0\"\ntls_cert = " + strconv.Quote(cert) + "\ntls_key = " + strconv.Quote(filepath.Join(dir, "missing-key")) + "\n"
		require.NoError(t, os.WriteFile(cfg, []byte(data), 0o600))
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()

		err := subject(ctx, []string{"-config", cfg})

		assert.ErrorContains(t, err, cert)
	})

	t.Run("Reports TLS failure with a nonblocking provider", func(t *testing.T) {
		dir := t.TempDir()
		cert := filepath.Join(dir, "missing-cert")
		cfg := filepath.Join(dir, "ganclaw.toml")
		data := "state_dir = " + strconv.Quote(dir) + "\nproviders = [\"claude\"]\n" +
			"[app]\nlisten = \"127.0.0.1:0\"\ntls_cert = " + strconv.Quote(cert) + "\ntls_key = " + strconv.Quote(filepath.Join(dir, "missing-key")) + "\n"
		require.NoError(t, os.WriteFile(cfg, []byte(data), 0o600))
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()

		err := subject(ctx, []string{"-config", cfg})

		assert.ErrorContains(t, err, cert)
	})

	t.Run("Reports missing TTS API key before starting providers", func(t *testing.T) {
		dir := t.TempDir()
		cfg := filepath.Join(dir, "ganclaw.toml")
		data := "state_dir = " + strconv.Quote(dir) + "\nproviders = [\"claude\"]\n" +
			"[app]\nlisten = \"127.0.0.1:0\"\n" +
			"[tts]\nprovider = \"elevenlabs\"\napi_key_env = \"GANCLAW_TEST_MISSING_TTS_KEY\"\nvoice_id = \"voice_1\"\n"
		require.NoError(t, os.WriteFile(cfg, []byte(data), 0o600))
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()

		err := subject(ctx, []string{"-config", cfg})

		assert.ErrorContains(t, err, "GANCLAW_TEST_MISSING_TTS_KEY is empty")
	})
}

func TestIsGanclawSecretVar(t *testing.T) {
	subject := isGanclawSecretVar

	t.Run("Filters GANCLAW_ variables and configured TTS API key env", func(t *testing.T) {
		cfg := &config.Config{TTS: config.TTS{APIKeyEnv: "ELEVENLABS_API_KEY"}}
		assert.True(t, subject(cfg, "GANCLAW_TELEGRAM_SUPPORT_TOKEN"))
		assert.True(t, subject(cfg, "ELEVENLABS_API_KEY"))
		assert.False(t, subject(cfg, "PATH"))
	})
}

func TestServeApp(t *testing.T) {
	subject := serveApp

	t.Run("Serves starting then the real handler on the same listener", func(t *testing.T) {
		cfg := config.App{Listen: "127.0.0.1:0"}
		ln, err := listenApp(cfg)
		require.NoError(t, err)
		ctx, cancel := context.WithCancel(context.Background())
		var h appStartup
		done := make(chan error, 1)
		go func() { done <- subject(ctx, cfg, ln, &h, logx.Discard) }()
		url := "http://" + ln.Addr().String() + "/app/v1/health"
		client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}}

		resp, err := client.Get(url)
		require.NoError(t, err, "the port answers before Ready")
		_, err = io.Copy(io.Discard, resp.Body)
		require.NoError(t, err)
		resp.Body.Close()
		assert.Equal(t, http.StatusServiceUnavailable, resp.StatusCode)

		h.Ready(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.WriteString(w, "up")
		}))
		resp, err = client.Get(url)
		require.NoError(t, err)
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		assert.Equal(t, http.StatusOK, resp.StatusCode)
		assert.Equal(t, "up", string(b))

		cancel()
		select {
		case err := <-done:
			assert.NoError(t, err, "shutting down is not an error")
		case <-time.After(10 * time.Second):
			t.Fatal("serveApp did not return after cancel")
		}
	})

	t.Run("Binding a busy address fails up front", func(t *testing.T) {
		busy, err := listenApp(config.App{Listen: "127.0.0.1:0"})
		require.NoError(t, err)
		defer busy.Close()

		_, err = listenApp(config.App{Listen: busy.Addr().String()})

		assert.ErrorContains(t, err, "app listen "+busy.Addr().String())
	})
}

func TestBuildAgent(t *testing.T) {
	subject := buildAgent

	t.Run("Inherits global drive settings when per-agent drive fields are empty", func(t *testing.T) {
		global := config.DriveMode{
			Provider:         "claude",
			CodexModel:       "gpt-5.4-mini",
			ClaudeModel:      "haiku",
			AntigravityModel: "gemini-fast",
		}
		a := config.Agent{
			Name:             "support",
			Workspace:        "/srv/agents/support",
			CodexModel:       "gpt-5.4",
			Sandbox:          "workspace-write",
			ClaudeModel:      "opus",
			PermissionMode:   "acceptEdits",
			AntigravityModel: "gemini-pro",
			AntigravityMode:  "auto",
		}

		got := subject(a, global, "appendix")

		assert.Equal(t, provider.Settings{
			CodexModel:       "gpt-5.4",
			CodexSandbox:     "workspace-write",
			ClaudeModel:      "opus",
			PermissionMode:   "acceptEdits",
			AntigravityModel: "gemini-pro",
			AntigravityMode:  "auto",
		}, got.Settings)
		assert.Equal(t, agent.DriveSettings{
			Provider: "claude",
			Settings: provider.Settings{
				CodexModel:       "gpt-5.4-mini",
				ClaudeModel:      "haiku",
				AntigravityModel: "gemini-fast",
			},
		}, got.Drive)
	})

	t.Run("Per-agent drive fields override global drive defaults individually", func(t *testing.T) {
		global := config.DriveMode{
			Provider:         "claude",
			CodexModel:       "gpt-5.4-mini",
			ClaudeModel:      "haiku",
			AntigravityModel: "gemini-fast",
		}
		a := config.Agent{
			Name:                  "sales",
			Workspace:             "/srv/agents/sales",
			DriveProvider:         "codex",
			DriveCodexModel:       "o4-mini",
			DriveAntigravityModel: "gemini-flash",
		}

		got := subject(a, global, "")

		assert.Equal(t, agent.DriveSettings{
			Provider: "codex",
			Settings: provider.Settings{
				CodexModel:       "o4-mini",
				ClaudeModel:      "haiku",
				AntigravityModel: "gemini-flash",
			},
		}, got.Drive)
	})
}
