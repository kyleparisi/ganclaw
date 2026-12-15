package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func writeConfig(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "ganclaw.toml")
	require.NoError(t, os.WriteFile(p, []byte(body), 0o600))
	return p
}

const validConfig = `
state_dir = "/var/lib/ganclaw"

[codex]
home = "/var/lib/ganclaw/codex"

[[agents]]
name = "assistant"
workspace = "/srv/agents/assistant"

[[agents]]
name = "mail"
workspace = "/srv/agents/mail"
instruction_files = ["SOUL.md"]

[[telegram]]
name = "assistant-bot"
agent = "assistant"
token_env = "TEST_TOKEN"
allow_users = [111, 222]
`

func TestLoad(t *testing.T) {
	subject := Load

	t.Run("Valid config gets defaults", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig))

		require.NoError(t, err)
		assert.Equal(t, "info", cfg.LogLevel)
		assert.Equal(t, []string{"codex", "claude"}, cfg.Providers)
		assert.Equal(t, 35*time.Minute, cfg.TurnTimeout.Duration)
		assert.Equal(t, 7*24*time.Hour, cfg.AttachmentRetention.Duration)
		assert.Equal(t, "/var/lib/ganclaw/codex", cfg.Codex.Home)
		assert.Equal(t, DefaultInstructionFiles, cfg.Agents[0].InstructionFiles)
		assert.Equal(t, []string{"SOUL.md"}, cfg.Agents[1].InstructionFiles)
		assert.Equal(t, []int64{111, 222}, cfg.Telegram[0].AllowUsers)

		a, ok := cfg.Agent("mail")
		assert.True(t, ok)
		assert.Equal(t, "/srv/agents/mail", a.Workspace)
		_, ok = cfg.Agent("nope")
		assert.False(t, ok)
	})

	t.Run("Explicit values override defaults", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, `log_level = "debug"
providers = ["claude"]
turn_timeout = "90s"
`+validConfig))

		require.NoError(t, err)
		assert.Equal(t, "debug", cfg.LogLevel)
		assert.Equal(t, []string{"claude"}, cfg.Providers)
		assert.Equal(t, 90*time.Second, cfg.TurnTimeout.Duration)
	})

	t.Run("Ergo is opt-in and uses US inference by default", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, "providers = [\"ergo\", \"codex\"]\n"+validConfig))
		require.NoError(t, err)
		assert.Equal(t, "us-west-2", cfg.Ergo.Region)
		assert.Equal(t, "us.amazon.ergo-1.0", cfg.Ergo.Model)
	})

	t.Run("Rejects invalid Ergo endpoints and model identifiers", func(t *testing.T) {
		_, err := subject(writeConfig(t, "providers = [\"ergo\"]\n"+validConfig+"\n[ergo]\nregion = \"bad.example.com\"\nmodel = \"amazon.ergo-1.0\"\n"))
		assert.ErrorContains(t, err, "ergo: region must be an AWS region")
		assert.ErrorContains(t, err, "ergo: model must be")
	})

	t.Run("Unknown keys are rejected", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+"\n[codex_typo]\nhome = \"x\"\n"))

		assert.ErrorContains(t, err, "unknown keys: codex_typo")
	})

	t.Run("Bot without allow_users is refused", func(t *testing.T) {
		_, err := subject(writeConfig(t, `
state_dir = "/tmp"
[[agents]]
name = "a"
workspace = "/w"
[[telegram]]
name = "open-bot"
agent = "a"
token_env = "T"
`))

		assert.ErrorContains(t, err, `telegram "open-bot": allow_users is required`)
	})

	t.Run("All structural errors are reported together", func(t *testing.T) {
		_, err := subject(writeConfig(t, `
providers = ["codex", "gemini"]
[[agents]]
name = "a"
[[agents]]
name = "a"
workspace = "/w"
[[telegram]]
name = "bot"
agent = "missing"
allow_users = [1]
[[telegram]]
name = "bot"
agent = "a"
token_env = "T"
allow_users = [1]
`))

		require.Error(t, err)
		for _, want := range []string{
			"state_dir is required",
			`unknown provider "gemini"`,
			`agent "a": workspace is required`,
			`duplicate name "a"`,
			`telegram "bot": unknown agent "missing"`,
			`telegram "bot": token_env is required`,
			`telegram: duplicate name "bot"`,
		} {
			assert.ErrorContains(t, err, want)
		}
	})

	t.Run("Transcription needs a model", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+"\n[transcribe]\nwhisper_bin = \"/opt/whisper-cli\"\n"))

		assert.ErrorContains(t, err, "transcribe: model is required")
	})

	t.Run("Transcription section is parsed", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+"\n[transcribe]\nwhisper_bin = \"/opt/whisper-cli\"\nmodel = \"/m/small.en.bin\"\nthreads = 2\n"))

		require.NoError(t, err)
		assert.Equal(t, Transcribe{WhisperBin: "/opt/whisper-cli", Model: "/m/small.en.bin", Threads: 2}, cfg.Transcribe)
	})

	t.Run("Contacts and API socket", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+`
[[contacts]]
name = "alex"
telegram_chat = 111
default_bot = "assistant-bot"

[openclaw_compat]
fallback_bin = "/opt/openclaw/bin/openclaw"
`))

		require.NoError(t, err)
		assert.Equal(t, "/var/lib/ganclaw/ganclaw.sock", cfg.APISocket, "defaults into state_dir")
		c, ok := cfg.Contact("alex")
		assert.True(t, ok)
		assert.Equal(t, int64(111), c.TelegramChat)
		assert.Equal(t, "/opt/openclaw/bin/openclaw", cfg.OpenClawCompat.FallbackBin)
	})

	t.Run("openclaw_compat defaults and notify validation", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig))
		require.NoError(t, err)
		assert.Equal(t, "main", cfg.OpenClawCompat.DefaultAgent)

		_, err = subject(writeConfig(t, validConfig+"\n[openclaw_compat]\nnotify = \"nobody\"\n"))
		assert.ErrorContains(t, err, `notify contact "nobody" is not defined`)
	})

	t.Run("MCP servers, web search and agent settings", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+`
[[mcp_servers]]
name = "browser"
command = "node"
args = ["cli.js", "--headless"]
env = { PLAYWRIGHT_BROWSERS_PATH = "/opt/pw" }
`))
		require.NoError(t, err)
		assert.Equal(t, "live", cfg.Codex.WebSearch)
		assert.Equal(t, []string{"WebSearch", "WebFetch"}, cfg.Claude.AllowedTools)
		assert.Equal(t, "/opt/pw", cfg.MCPServers[0].Env["PLAYWRIGHT_BROWSERS_PATH"])
	})

	t.Run("MCP servers and settings are validated", func(t *testing.T) {
		body := strings.Replace(validConfig, `name = "mail"`, "name = \"mail\"\nsandbox = \"yolo\"", 1)
		body = strings.Replace(body, `home = "/var/lib/ganclaw/codex"`, "home = \"/var/lib/ganclaw/codex\"\nweb_search = \"sometimes\"", 1)
		_, err := subject(writeConfig(t, body+`
[[mcp_servers]]
name = "bad name"
[[mcp_servers]]
name = "dup"
command = "a"
[[mcp_servers]]
name = "dup"
command = "b"
`))
		require.Error(t, err)
		for _, want := range []string{
			`agent "mail": sandbox must be`,
			`web_search must be live, cached or disabled`,
			`mcp_servers[0]: name must be`,
			`mcp server "bad name": command is required`,
			`mcp_servers: duplicate name "dup"`,
		} {
			assert.ErrorContains(t, err, want)
		}
	})

	t.Run("Monitor defaults and validation", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig))
		require.NoError(t, err)
		assert.Equal(t, 5*time.Minute, cfg.Monitor.BotStaleAfter.Duration)
		assert.Equal(t, 6*time.Hour, cfg.Monitor.RemindEvery.Duration)

		_, err = subject(writeConfig(t, validConfig+"\n[monitor]\nnotify = \"nobody\"\nvia = \"ghost\"\n[[monitor.probes]]\nname = \"tunnel\"\n"))
		assert.ErrorContains(t, err, `monitor: notify contact "nobody" is not defined`)
		assert.ErrorContains(t, err, `monitor: unknown via bot "ghost"`)
		assert.ErrorContains(t, err, "monitor.probes[0]: name and url are required")
	})

	t.Run("Contacts are validated", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[[contacts]]
name = "alex"
default_bot = "ghost"
[[contacts]]
name = "alex"
[[contacts]]
telegram_chat = 1
`))

		assert.ErrorContains(t, err, `contact "alex": unknown default_bot "ghost"`)
		assert.ErrorContains(t, err, `contacts: duplicate name "alex"`)
		assert.ErrorContains(t, err, "contacts[2]: name is required")
	})

	t.Run("Invalid duration is an error", func(t *testing.T) {
		_, err := subject(writeConfig(t, `turn_timeout = "soon"`+validConfig))

		assert.ErrorContains(t, err, "soon")
	})

	t.Run("Missing file is an error", func(t *testing.T) {
		_, err := subject(filepath.Join(t.TempDir(), "nope.toml"))

		assert.Error(t, err)
	})
}

func TestTelegramToken(t *testing.T) {
	subject := Telegram{Name: "bot", TokenEnv: "GANCLAW_TEST_TOKEN"}

	t.Run("Reads and trims the named variable", func(t *testing.T) {
		tok, err := subject.Token(func(k string) string {
			assert.Equal(t, "GANCLAW_TEST_TOKEN", k)
			return "  123:abc\n"
		})

		require.NoError(t, err)
		assert.Equal(t, "123:abc", tok)
	})

	t.Run("Empty variable is an error naming it", func(t *testing.T) {
		_, err := subject.Token(func(string) string { return "" })

		assert.ErrorContains(t, err, "GANCLAW_TEST_TOKEN is empty")
	})
}

func TestAppConfig(t *testing.T) {
	load := func(app string) (*Config, error) {
		return Load(writeConfig(t, validConfig+"\n"+app))
	}

	t.Run("Off by default", func(t *testing.T) {
		c, err := load("")
		require.NoError(t, err)
		assert.False(t, c.App.Enabled())
	})

	t.Run("Loopback without TLS, behind a proxy", func(t *testing.T) {
		c, err := load("[app]\nlisten = \"127.0.0.1:8443\"\npublic_url = \"https://g.example.com\"")
		require.NoError(t, err)
		assert.True(t, c.App.Enabled())
		assert.Equal(t, "https://g.example.com", c.App.PublicURL)
	})

	t.Run("Public address with TLS", func(t *testing.T) {
		_, err := load("[app]\nlisten = \"0.0.0.0:8443\"\ntls_cert = \"/c.pem\"\ntls_key = \"/k.pem\"")
		require.NoError(t, err)
	})

	for name, tc := range map[string]struct{ app, want string }{
		"public without TLS":  {"[app]\nlisten = \"0.0.0.0:8443\"", "not a loopback address"},
		"half TLS":            {"[app]\nlisten = \"127.0.0.1:1\"\ntls_cert = \"/c.pem\"", "both tls_cert and tls_key"},
		"bad listen":          {"[app]\nlisten = \"nope\"", "listen \"nope\""},
		"bad public_url":      {"[app]\nlisten = \"127.0.0.1:1\"\npublic_url = \"g.example\"", "public_url"},
		"keys without listen": {"[app]\npublic_url = \"https://g.example\"", "listen is required"},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := load(tc.app)
			require.Error(t, err)
			assert.Contains(t, err.Error(), tc.want)
		})
	}
}

func TestMachines(t *testing.T) {
	subject := Load
	t.Run("Loads a machine with SSH and a browser", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+`
[[mcp_servers]]
name = "chrome_build"
command = "browser-mcp"
[[machines]]
name = "build_mac"
description = "Mac for development"
capabilities = ["Xcode", "iOS simulator"]
browser_server = "chrome_build"
[machines.ssh]
host = "127.0.0.1"
port = 2222
user = "alex"
identity_file = "/keys/build"
`))
		require.NoError(t, err)
		require.Len(t, cfg.Machines, 1)
		assert.Equal(t, Machine{Name: "build_mac", Description: "Mac for development", Capabilities: []string{"Xcode", "iOS simulator"}, BrowserServer: "chrome_build", SSH: MachineSSH{Host: "127.0.0.1", Port: 2222, User: "alex", IdentityFile: "/keys/build"}}, cfg.Machines[0])
	})
	t.Run("Rejects duplicate names and invalid connections", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[[machines]]
name = "build_mac"
browser_server = "missing"
[machines.ssh]
port = 65536
[[machines]]
name = "build_mac"
[[machines]]
name = "invalid name"
[machines.ssh]
host = "-oProxyCommand=bad"
`))
		require.Error(t, err)
		assert.ErrorContains(t, err, `unknown browser_server "missing"`)
		assert.ErrorContains(t, err, "ssh.host is required")
		assert.ErrorContains(t, err, "ssh.port must be between")
		assert.ErrorContains(t, err, `machines: duplicate name "build_mac"`)
		assert.ErrorContains(t, err, "ssh.host or browser_server is required")
		assert.ErrorContains(t, err, "name must be letters, digits")
		assert.ErrorContains(t, err, "ssh.host must be a hostname")
	})
	t.Run("SSH alias can use existing client settings", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+`
[[machines]]
name = "build_mac"
[machines.ssh]
host = "build-mac"
`))
		require.NoError(t, err)
		assert.Zero(t, cfg.Machines[0].SSH.Port)
	})
	t.Run("Browser access does not require SSH", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[[mcp_servers]]
name = "chrome_build"
command = "browser-mcp"
[[machines]]
name = "build_mac"
browser_server = "chrome_build"
`))
		require.NoError(t, err)
	})
}

func TestTTSConfig(t *testing.T) {
	subject := Load

	t.Run("Disabled when omitted", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig))
		require.NoError(t, err)
		assert.False(t, cfg.TTS.Enabled())
		assert.Zero(t, cfg.TTS)
	})

	t.Run("Applies ElevenLabs free-tier defaults when enabled", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+`
[tts]
provider = "elevenlabs"
api_key_env = "GANCLAW_ELEVENLABS_API_KEY"
voice_id = "JBFqnCBsd6RMkjVDRZzb"
`))
		require.NoError(t, err)
		assert.True(t, cfg.TTS.Enabled())
		assert.Equal(t, "elevenlabs", cfg.TTS.Provider)
		assert.Equal(t, "GANCLAW_ELEVENLABS_API_KEY", cfg.TTS.APIKeyEnv)
		assert.Equal(t, "JBFqnCBsd6RMkjVDRZzb", cfg.TTS.VoiceID)
		assert.Equal(t, "eleven_flash_v2_5", cfg.TTS.Model)
		assert.Equal(t, "mp3_44100_128", cfg.TTS.OutputFormat)
		assert.Equal(t, 15*time.Second, cfg.TTS.Timeout.Duration)
	})

	t.Run("Allows overriding model, output_format and timeout", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, validConfig+`
[tts]
provider = "elevenlabs"
api_key_env = "GANCLAW_ELEVENLABS_API_KEY"
voice_id = "voice_1"
model = "eleven_turbo_v2_5"
output_format = "mp3_22050_32"
timeout = "8s"
`))
		require.NoError(t, err)
		assert.Equal(t, "eleven_turbo_v2_5", cfg.TTS.Model)
		assert.Equal(t, "mp3_22050_32", cfg.TTS.OutputFormat)
		assert.Equal(t, 8*time.Second, cfg.TTS.Timeout.Duration)
	})

	t.Run("Rejects other tts keys when provider is omitted", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[tts]
voice_id = "voice_1"
`))
		assert.ErrorContains(t, err, "tts: provider is required")
	})

	t.Run("Rejects unknown provider and missing required fields", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[tts]
provider = "unknown"
`))
		require.Error(t, err)
		assert.ErrorContains(t, err, `tts: unknown provider "unknown"`)
		assert.ErrorContains(t, err, "tts: api_key_env is required")
		assert.ErrorContains(t, err, "tts: voice_id is required")
	})

	t.Run("Rejects unsafe voice_id and negative timeout", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[tts]
provider = "elevenlabs"
api_key_env = "GANCLAW_ELEVENLABS_API_KEY"
voice_id = "../secret"
timeout = "-1s"
`))
		require.Error(t, err)
		assert.ErrorContains(t, err, "tts: voice_id must contain only")
		assert.ErrorContains(t, err, "tts: timeout must not be negative")
	})
}

func TestTTSAPIKey(t *testing.T) {
	subject := TTS{Provider: "elevenlabs", APIKeyEnv: "GANCLAW_ELEVENLABS_API_KEY", VoiceID: "voice_1"}

	t.Run("Reads and trims the named environment variable", func(t *testing.T) {
		key, err := subject.APIKey(func(k string) string {
			assert.Equal(t, "GANCLAW_ELEVENLABS_API_KEY", k)
			return "  sk_example_123\n"
		})
		require.NoError(t, err)
		assert.Equal(t, "sk_example_123", key)
	})

	t.Run("Empty variable is an error naming the variable", func(t *testing.T) {
		_, err := subject.APIKey(func(string) string { return "  " })
		assert.ErrorContains(t, err, "GANCLAW_ELEVENLABS_API_KEY is empty")
	})
}

func TestDriveModeConfig(t *testing.T) {
	subject := Load

	t.Run("Parses global and per-agent drive mode settings", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, `
state_dir = "/var/lib/ganclaw"
providers = ["codex", "claude", "antigravity"]

[app]
listen = "127.0.0.1:8443"

[app.drive]
provider = "claude"
codex_model = "gpt-5.4-mini"
claude_model = "haiku"
antigravity_model = "gemini-fast"

[[agents]]
name = "assistant"
workspace = "/srv/agents/assistant"

[[agents]]
name = "sales"
workspace = "/srv/agents/sales"
drive_provider = "antigravity"
drive_codex_model = "o4-mini"
drive_claude_model = "sonnet"
drive_antigravity_model = "gemini-flash"
`))
		require.NoError(t, err)
		assert.Equal(t, DriveMode{
			Provider:         "claude",
			CodexModel:       "gpt-5.4-mini",
			ClaudeModel:      "haiku",
			AntigravityModel: "gemini-fast",
		}, cfg.App.Drive)

		sales, ok := cfg.Agent("sales")
		require.True(t, ok)
		assert.Equal(t, "antigravity", sales.DriveProvider)
		assert.Equal(t, "o4-mini", sales.DriveCodexModel)
		assert.Equal(t, "sonnet", sales.DriveClaudeModel)
		assert.Equal(t, "gemini-flash", sales.DriveAntigravityModel)
	})

	t.Run("Rejects unknown global drive provider", func(t *testing.T) {
		_, err := subject(writeConfig(t, validConfig+`
[app]
listen = "127.0.0.1:8443"

[app.drive]
provider = "unknown-ai"
`))
		assert.ErrorContains(t, err, `app.drive: provider: unknown provider "unknown-ai"`)
	})

	t.Run("Rejects global drive provider not listed in providers", func(t *testing.T) {
		_, err := subject(writeConfig(t, `
providers = ["codex"]
`+validConfig+`
[app]
listen = "127.0.0.1:8443"

[app.drive]
provider = "claude"
`))
		assert.ErrorContains(t, err, `app.drive: provider "claude" is not in providers`)
	})

	t.Run("Rejects unknown per-agent drive provider", func(t *testing.T) {
		body := strings.Replace(validConfig, `name = "mail"`, "name = \"mail\"\ndrive_provider = \"bogus\"", 1)
		_, err := subject(writeConfig(t, body))
		assert.ErrorContains(t, err, `agent "mail": drive_provider: unknown provider "bogus"`)
	})

	t.Run("Rejects per-agent drive provider not listed in providers", func(t *testing.T) {
		body := strings.Replace(validConfig, `name = "mail"`, "name = \"mail\"\ndrive_provider = \"antigravity\"", 1)
		_, err := subject(writeConfig(t, body))
		assert.ErrorContains(t, err, `agent "mail": drive_provider "antigravity" is not in providers`)
	})

	t.Run("Allows depth-1 parent links between configured agents", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, `
state_dir = "/var/lib/ganclaw"

[[agents]]
name = "coo"
workspace = "/srv/agents/coo"

[[agents]]
name = "sales"
workspace = "/srv/agents/sales"
parent = "coo"

[[agents]]
name = "support"
workspace = "/srv/agents/support"
parent = "coo"

[[agents]]
name = "alerts"
workspace = "/srv/agents/alerts"
`))
		require.NoError(t, err)
		sales, ok := cfg.Agent("sales")
		require.True(t, ok)
		assert.Equal(t, "coo", sales.Parent)
		alerts, ok := cfg.Agent("alerts")
		require.True(t, ok)
		assert.Empty(t, alerts.Parent)
	})

	t.Run("Rejects unknown parent, self-parent, and depth greater than 1", func(t *testing.T) {
		_, err := subject(writeConfig(t, `
state_dir = "/var/lib/ganclaw"

[[agents]]
name = "coo"
workspace = "/srv/agents/coo"

[[agents]]
name = "sales"
workspace = "/srv/agents/sales"
parent = "coo"

[[agents]]
name = "nested"
workspace = "/srv/agents/nested"
parent = "sales"

[[agents]]
name = "orphan"
workspace = "/srv/agents/orphan"
parent = "missing"

[[agents]]
name = "loop"
workspace = "/srv/agents/loop"
parent = "loop"

[[agents]]
name = "cycle-a"
workspace = "/srv/agents/cycle-a"
parent = "cycle-b"

[[agents]]
name = "cycle-b"
workspace = "/srv/agents/cycle-b"
parent = "cycle-a"
`))
		assert.ErrorContains(t, err, `agent "nested": parent "sales" already has a parent (max tree depth is 1)`)
		assert.ErrorContains(t, err, `agent "orphan": unknown parent "missing"`)
		assert.ErrorContains(t, err, `agent "loop": cannot be its own parent`)
		assert.ErrorContains(t, err, `agent "cycle-a": parent "cycle-b" already has a parent (max tree depth is 1)`)
		assert.ErrorContains(t, err, `agent "cycle-b": parent "cycle-a" already has a parent (max tree depth is 1)`)
	})

	t.Run("Validates optional timezone and falls back to Local when omitted", func(t *testing.T) {
		cfg, err := subject(writeConfig(t, "timezone = \"America/New_York\"\n"+validConfig))
		require.NoError(t, err)
		assert.Equal(t, "America/New_York", cfg.Timezone)
		assert.Equal(t, "America/New_York", cfg.Location().String())

		def, err := subject(writeConfig(t, validConfig))
		require.NoError(t, err)
		assert.Equal(t, time.Local, def.Location())

		_, err = subject(writeConfig(t, "timezone = \"Mars/Olympus\"\n"+validConfig))
		assert.ErrorContains(t, err, `timezone "Mars/Olympus"`)
	})
}
