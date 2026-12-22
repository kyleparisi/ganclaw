package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestParseDesktopMCPFlags(t *testing.T) {
	subject := parseDesktopMCPFlags

	t.Run("Requires url flag", func(t *testing.T) {
		_, err := subject(nil, func(string) string { return "" })

		require.Error(t, err)
		assert.Equal(t, exitUsage, exitCode(err))
	})

	t.Run("Rejects specifying both token-file and token-env", func(t *testing.T) {
		_, err := subject([]string{"-url", "http://127.0.0.1:9444", "-token-file", "/tmp/tok", "-token-env", "TOK"}, func(string) string { return "x" })

		require.Error(t, err)
		assert.Equal(t, exitUsage, exitCode(err))
	})

	t.Run("Reads and trims bearer token from token-file", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "desktop.token")
		require.NoError(t, os.WriteFile(p, []byte("  tok-abc-123\n"), 0o600))

		cfg, err := subject([]string{"-url", "http://127.0.0.1:9444", "-token-file", p, "-timeout", "12s"}, func(string) string { return "" })

		require.NoError(t, err)
		assert.Equal(t, "http://127.0.0.1:9444", cfg.BaseURL)
		assert.Equal(t, "tok-abc-123", cfg.Token)
		assert.Equal(t, 12*time.Second, cfg.Timeout)
	})

	t.Run("Reads bearer token from token-env", func(t *testing.T) {
		cfg, err := subject([]string{"-url", "http://127.0.0.1:9444", "-token-env", "GANCLAW_DESKTOP_TOKEN"}, func(k string) string {
			assert.Equal(t, "GANCLAW_DESKTOP_TOKEN", k)
			return "env-tok\n"
		})

		require.NoError(t, err)
		assert.Equal(t, "env-tok", cfg.Token)
	})

	t.Run("Requires token unless insecure-no-auth is set", func(t *testing.T) {
		_, err := subject([]string{"-url", "http://127.0.0.1:9444"}, func(string) string { return "" })

		require.Error(t, err)
		assert.Equal(t, exitUsage, exitCode(err))

		cfg, err := subject([]string{"-url", "http://127.0.0.1:9444", "-insecure-no-auth"}, func(string) string { return "" })
		require.NoError(t, err)
		assert.Empty(t, cfg.Token)
	})

	t.Run("Fails when token-env is empty", func(t *testing.T) {
		_, err := subject([]string{"-url", "http://127.0.0.1:9444", "-token-env", "MISSING_VAR"}, func(string) string { return "" })

		require.Error(t, err)
		assert.Contains(t, err.Error(), "MISSING_VAR")
	})
}
