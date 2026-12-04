package main

import (
	"context"
	"testing"

	"github.com/kyleparisi/ganclaw/internal/config"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestErgoOverrides(t *testing.T) {
	subject := ergoOverrides
	t.Run("Configures Bedrock and keeps MCP tools while disabling built-in search", func(t *testing.T) {
		cfg := &config.Config{Codex: config.Codex{WebSearch: "live"}, Ergo: config.Ergo{Region: "us-west-2"}}
		got := subject(cfg, []config.MCPServer{{Name: "tools", Command: "tool-server"}})
		assert.Contains(t, got, `web_search="disabled"`)
		assert.NotContains(t, got, `web_search="live"`)
		assert.Contains(t, got, `mcp_servers.tools.command="tool-server"`)
		assert.Contains(t, got, `model_providers.bedrock-runtime.base_url="https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1"`)
		assert.Contains(t, got, `shell_environment_policy.exclude=["AWS_BEARER_TOKEN_BEDROCK"]`)
		assert.Equal(t, "live", cfg.Codex.WebSearch)
	})
}

func TestErgoProvider(t *testing.T) {
	subject := &ergoProvider{backend: &provider.WarmFuncs{
		Funcs: provider.Funcs{RunFunc: func(_ context.Context, req provider.Request) (provider.Result, error) {
			assert.Empty(t, req.Settings.CodexModel)
			assert.Equal(t, "read-only", req.Settings.CodexSandbox)
			assert.Equal(t, "session", req.Session)
			return provider.Result{Text: "answer", Session: "session"}, nil
		}},
		WarmFunc: func(_ context.Context, req provider.Request) (string, error) {
			assert.Empty(t, req.Settings.CodexModel)
			return "session", nil
		},
	}}
	t.Run("Keeps Codex model overrides out of Ergo turns", func(t *testing.T) {
		req := provider.Request{Session: "session", Settings: provider.Settings{CodexModel: "other-model", CodexSandbox: "read-only"}}
		result, err := subject.Run(context.Background(), req)
		require.NoError(t, err)
		assert.Equal(t, "answer", result.Text)
		assert.Equal(t, "ergo", subject.Name())
		_, err = subject.Warm(context.Background(), req)
		require.NoError(t, err)
	})
	t.Run("Rejects image input before sending a request", func(t *testing.T) {
		_, err := subject.Run(context.Background(), provider.Request{Attachments: []provider.Attachment{{Kind: provider.KindImage}}})
		assert.ErrorIs(t, err, provider.ErrUnsupported)
	})
}
