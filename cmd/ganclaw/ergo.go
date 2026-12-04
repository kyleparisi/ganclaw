package main

import (
	"context"
	"fmt"

	"github.com/kyleparisi/ganclaw/internal/config"
	"github.com/kyleparisi/ganclaw/internal/provider"
)

func ergoOverrides(cfg *config.Config, servers []config.MCPServer) []string {
	copyConfig := *cfg
	copyConfig.Codex.WebSearch = "disabled"
	return append(codexOverrides(&copyConfig, servers),
		"model_provider=\"bedrock-runtime\"", "model_reasoning_effort=\"medium\"",
		"model_context_window=1048568", "model_providers.bedrock-runtime.name=\"Amazon Bedrock\"",
		"model_providers.bedrock-runtime.base_url="+tomlString("https://bedrock-runtime."+cfg.Ergo.Region+".amazonaws.com/openai/v1"),
		"model_providers.bedrock-runtime.env_key=\"AWS_BEARER_TOKEN_BEDROCK\"",
		"model_providers.bedrock-runtime.wire_api=\"responses\"",
		"shell_environment_policy.exclude=[\"AWS_BEARER_TOKEN_BEDROCK\"]")
}

// ergoProvider uses Codex as an agent runtime but keeps its sessions and
// model selection separate from the ordinary Codex provider.
type ergoProvider struct {
	backend interface {
		provider.Provider
		provider.Warmer
	}
}

func (p *ergoProvider) Name() string { return "ergo" }

func (p *ergoProvider) Run(ctx context.Context, req provider.Request) (provider.Result, error) {
	for _, attachment := range req.Attachments {
		if attachment.Kind == provider.KindImage {
			return provider.Result{}, fmt.Errorf("%w: ergo does not support image inputs", provider.ErrUnsupported)
		}
	}
	req.Settings.CodexModel = ""
	return p.backend.Run(ctx, req)
}

func (p *ergoProvider) Warm(ctx context.Context, req provider.Request) (string, error) {
	req.Settings.CodexModel = ""
	return p.backend.Warm(ctx, req)
}

func (p *ergoProvider) Close() error { return p.backend.Close() }
