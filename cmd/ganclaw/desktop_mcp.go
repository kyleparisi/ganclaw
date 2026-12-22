package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/kyleparisi/ganclaw/internal/desktopmcp"
)

func parseDesktopMCPFlags(args []string, getenv func(string) string) (desktopmcp.ClientConfig, error) {
	fs := flag.NewFlagSet("desktop-mcp", flag.ContinueOnError)
	rawURL := fs.String("url", "", "desktop helper base URL (e.g. http://127.0.0.1:9444)")
	tokenFile := fs.String("token-file", "", "path to a file holding the helper bearer token (mode 0600)")
	tokenEnv := fs.String("token-env", "", "environment variable holding the helper bearer token")
	insecureNoAuth := fs.Bool("insecure-no-auth", false, "allow connecting without a bearer token (local debugging only)")
	timeout := fs.Duration("timeout", 30*time.Second, "per-request HTTP timeout")
	if err := fs.Parse(args); err != nil {
		return desktopmcp.ClientConfig{}, &exitError{code: exitUsage, err: err}
	}
	if *rawURL == "" {
		return desktopmcp.ClientConfig{}, &exitError{code: exitUsage, err: errors.New("desktop-mcp: -url is required")}
	}
	if *tokenFile != "" && *tokenEnv != "" {
		return desktopmcp.ClientConfig{}, &exitError{code: exitUsage, err: errors.New("desktop-mcp: specify at most one of -token-file or -token-env")}
	}
	var token string
	if *tokenFile != "" {
		raw, err := os.ReadFile(*tokenFile)
		if err != nil {
			return desktopmcp.ClientConfig{}, fmt.Errorf("desktop-mcp: read token file: %w", err)
		}
		token = strings.TrimSpace(string(raw))
		if token == "" {
			return desktopmcp.ClientConfig{}, fmt.Errorf("desktop-mcp: token file %s is empty", *tokenFile)
		}
	} else if *tokenEnv != "" {
		token = strings.TrimSpace(getenv(*tokenEnv))
		if token == "" {
			return desktopmcp.ClientConfig{}, fmt.Errorf("desktop-mcp: environment variable %s is empty", *tokenEnv)
		}
	} else if !*insecureNoAuth {
		return desktopmcp.ClientConfig{}, &exitError{
			code: exitUsage,
			err:  errors.New("desktop-mcp: -token-file or -token-env is required (or pass -insecure-no-auth for local debugging)"),
		}
	}
	return desktopmcp.ClientConfig{
		BaseURL: *rawURL,
		Token:   token,
		Timeout: *timeout,
	}, nil
}

// cmdDesktopMCP serves a stdio MCP bridge to a macOS desktop automation helper
// listening over loopback HTTP (usually reached through the Mac's reverse SSH tunnel).
func cmdDesktopMCP(ctx context.Context, args []string) error {
	cfg, err := parseDesktopMCPFlags(args, os.Getenv)
	if err != nil {
		return err
	}
	c, err := desktopmcp.NewClient(cfg)
	if err != nil {
		return &exitError{code: exitUsage, err: err}
	}
	s := desktopmcp.NewServer(desktopmcp.Deps{
		State:      c.State,
		Snapshot:   c.Snapshot,
		Screenshot: c.Screenshot,
		Act:        c.Act,
		Clipboard:  c.Clipboard,
		Task:       c.Task,
	}, version)
	return s.Run(ctx, &mcp.StdioTransport{})
}
