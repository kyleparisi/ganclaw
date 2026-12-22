// Package config loads ganclaw's TOML configuration. Secrets are never
// stored in the file: bots reference environment variables by name.
package config

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/BurntSushi/toml"
	"github.com/kyleparisi/ganclaw/internal/apns"
	"github.com/kyleparisi/ganclaw/internal/tts"
)

type Config struct {
	LogLevel string `toml:"log_level"`
	// Timezone is an optional IANA timezone name (e.g. "America/New_York")
	// used for wall-clock reminders and open-item follow_up dates; defaults
	// to the server's local timezone.
	Timezone string `toml:"timezone"`
	// StateDir holds ganclaw's SQLite database.
	StateDir string `toml:"state_dir"`
	// Providers is the fallback order, e.g. ["codex", "claude"].
	Providers []string `toml:"providers"`
	// TurnTimeout bounds a single agent turn across all providers.
	TurnTimeout Duration `toml:"turn_timeout"`
	// AttachmentRetention is how long files users send are kept in
	// <workspace>/.ganclaw/attachments.
	AttachmentRetention Duration `toml:"attachment_retention"`
	// APISocket is the local API's Unix socket; default
	// <state_dir>/ganclaw.sock. Only its owner can connect.
	APISocket string `toml:"api_socket"`

	Codex       Codex       `toml:"codex"`
	Ergo        Ergo        `toml:"ergo"`
	Claude      Claude      `toml:"claude"`
	Antigravity Antigravity `toml:"antigravity"`
	Transcribe  Transcribe  `toml:"transcribe"`
	TTS         TTS         `toml:"tts"`
	Agents      []Agent     `toml:"agents"`
	Telegram    []Telegram  `toml:"telegram"`
	Contacts    []Contact   `toml:"contacts"`
	MCPServers  []MCPServer `toml:"mcp_servers"`
	Machines    []Machine   `toml:"machines"`

	OpenClawCompat OpenClawCompat `toml:"openclaw_compat"`

	Monitor Monitor `toml:"monitor"`

	App App `toml:"app"`

	// DisableAgentTools stops ganclaw registering its own MCP server
	// ("ganclaw": send_message, ask_agent, hand_off, list_agents) with
	// every agent.
	DisableAgentTools bool `toml:"disable_agent_tools"`
}

// Contact names a person so scripts can address them without chat IDs.
type Contact struct {
	Name string `toml:"name"`
	// TelegramChat is the person's chat ID (their user ID for private
	// chats), the same for every bot.
	TelegramChat int64 `toml:"telegram_chat"`
	// DefaultBot is used when a request doesn't pick one with --via.
	DefaultBot string `toml:"default_bot"`
}

// App configures the channel for ganclaw's native apps: HTTPS for requests
// and a WebSocket for live updates. Off unless Listen is set.
type App struct {
	APNs     apns.Config `toml:"apns"`
	Drive    DriveMode   `toml:"drive"`
	Realtime Realtime    `toml:"realtime"`
	// Listen is the address to serve on, e.g. "0.0.0.0:8443". Without
	// TLSCert/TLSKey it must be a loopback address, for use behind a
	// reverse proxy that terminates TLS: device tokens never cross the
	// network in the clear.
	Listen  string `toml:"listen"`
	TLSCert string `toml:"tls_cert"`
	TLSKey  string `toml:"tls_key"`
	// PublicURL is how phones reach this server, e.g.
	// "https://ganclaw.example.com". `ganclaw app pair` shows it.
	PublicURL string `toml:"public_url"`
}

// DriveMode configures an optional preferred provider and per-provider model
// overrides for conversational drive-mode turns in the native app and for
// delegated runs that explicitly request fast=true (hand_off, ask_agent, or
// POST /v1/run). Regular background work keeps the agent's normal settings.
type DriveMode struct {
	// Provider prefers this configured provider for drive-mode turns, falling
	// back to the remaining configured providers if it is unavailable.
	Provider         string `toml:"provider"`
	CodexModel       string `toml:"codex_model"`
	ClaudeModel      string `toml:"claude_model"`
	AntigravityModel string `toml:"antigravity_model"`
}

// Realtime configures live full-duplex WebRTC voice for native app Drive Mode
// using Codex's built-in realtime v3 conversation (ChatGPT subscription login,
// no extra API key). Disabled unless Enabled is true.
type Realtime struct {
	Enabled bool `toml:"enabled"`
	// Voice selects the Codex realtime voice (e.g. "marin", "cedar", "alloy",
	// "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"). Optional.
	Voice string `toml:"voice"`
}

// Enabled reports whether the app channel is configured.
func (a App) Enabled() bool { return a.Listen != "" }

// Monitor configures `ganclaw check`.
type Monitor struct {
	// Notify is the contact that receives alerts. Required for check.
	Notify string `toml:"notify"`
	// Via is the bot alerts are sent through; default the contact's
	// default_bot. Its token is also used to alert directly when ganclaw
	// itself is down.
	Via string `toml:"via"`
	// BotStaleAfter: a bot that hasn't reached Telegram for this long is a
	// problem; default 5m.
	BotStaleAfter Duration `toml:"bot_stale_after"`
	// RemindEvery repeats alerts for ongoing problems; default 6h.
	RemindEvery Duration       `toml:"remind_every"`
	Probes      []MonitorProbe `toml:"probes"`
}

// MonitorProbe is an HTTP URL the gateway fetches (as its service user)
// for health checks, e.g. a tunnel endpoint.
type MonitorProbe struct {
	Name string `toml:"name"`
	URL  string `toml:"url"`
	// DownAfter is how long it may fail before an alert; default 0.
	DownAfter Duration `toml:"down_after"`
}

// OpenClawCompat configures `ganclaw openclaw-compat`.
type OpenClawCompat struct {
	// FallbackBin is the real openclaw CLI, used for bots and agents
	// ganclaw doesn't know yet. Empty disables the fallback.
	FallbackBin string `toml:"fallback_bin"`
	// DefaultAgent handles `system event` calls without a session key;
	// default "main".
	DefaultAgent string `toml:"default_agent"`
	// Notify is the contact that receives replies to system events whose
	// session key doesn't name a chat.
	Notify string `toml:"notify"`
}

type Codex struct {
	Bin     string `toml:"bin"`
	Home    string `toml:"home"`
	Model   string `toml:"model"`
	Sandbox string `toml:"sandbox"`
	// WebSearch is codex's web_search mode: live (default), cached or
	// disabled.
	WebSearch string `toml:"web_search"`
}

// Ergo uses a separate Codex app-server and its own persistent session directory.
type Ergo struct {
	Region string `toml:"region"`
	Model  string `toml:"model"`
}

type Antigravity struct {
	Bin   string `toml:"bin"`
	Model string `toml:"model"`
	Mode  string `toml:"mode"`
}

type Claude struct {
	Bin            string   `toml:"bin"`
	ConfigDir      string   `toml:"config_dir"`
	Model          string   `toml:"model"`
	PermissionMode string   `toml:"permission_mode"`
	ExtraArgs      []string `toml:"extra_args"`
	// AllowedTools run without a permission prompt; default WebSearch and
	// WebFetch. Tools from [[mcp_servers]] are always allowed.
	AllowedTools []string `toml:"allowed_tools"`
}

// MCPServer is a stdio MCP server given to every agent, under both codex
// and claude. Its command, args and env appear in the process list: keep
// secrets out of them.
type MCPServer struct {
	Name    string            `toml:"name"`
	Command string            `toml:"command"`
	Args    []string          `toml:"args"`
	Env     map[string]string `toml:"env"`
	// ToolTimeoutSec bounds each tool call under codex; 0 = codex default.
	ToolTimeoutSec int `toml:"tool_timeout_sec"`
	// Description tells agents when to use this server; it is added to
	// every agent's instructions.
	Description string `toml:"description"`
}

// Machine describes a remote computer in every agent's instructions.
// It does not create a tool or grant access; agents use their terminal and
// the named browser MCP server. Store key paths here, never key contents.
type Machine struct {
	Name          string     `toml:"name"`
	Description   string     `toml:"description"`
	Capabilities  []string   `toml:"capabilities"`
	BrowserServer string     `toml:"browser_server"`
	SSH           MachineSSH `toml:"ssh"`
}

type MachineSSH struct {
	Host         string `toml:"host"`
	Port         int    `toml:"port"`
	User         string `toml:"user"`
	IdentityFile string `toml:"identity_file"`
}

// Transcribe configures local voice-note transcription with whisper.cpp.
// Disabled unless WhisperBin is set.
type Transcribe struct {
	WhisperBin string `toml:"whisper_bin"`
	Model      string `toml:"model"`
	Language   string `toml:"language"`
	FFmpegBin  string `toml:"ffmpeg_bin"`
	Threads    int    `toml:"threads"`
}

// TTS configures optional server-side text-to-speech for native app clients.
// Disabled unless Provider is set.
type TTS struct {
	// Provider names the TTS backend (currently "elevenlabs").
	Provider string `toml:"provider"`
	// APIKeyEnv names the environment variable holding the provider API key.
	APIKeyEnv string `toml:"api_key_env"`
	// VoiceID selects the voice on the provider.
	VoiceID string `toml:"voice_id"`
	// Model selects the synthesis model; default "eleven_flash_v2_5" (low
	// latency and 0.5x credit usage on the ElevenLabs free tier). Eleven v3/v4
	// models (e.g. "eleven_v4_turbo") automatically use ElevenLabs' Text to
	// Dialogue WebSocket endpoint.
	Model string `toml:"model"`
	// OutputFormat selects the provider audio format; default "mp3_44100_128".
	OutputFormat string `toml:"output_format"`
	// Timeout bounds a single synthesis request; default 15s.
	Timeout Duration `toml:"timeout"`
}

// Enabled reports whether server-side TTS is configured.
func (t TTS) Enabled() bool { return t.Provider != "" }

// APIKey reads the TTS API key from its environment variable.
func (t TTS) APIKey(getenv func(string) string) (string, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	v := strings.TrimSpace(getenv(t.APIKeyEnv))
	if v == "" {
		return "", fmt.Errorf("tts: environment variable %s is empty", t.APIKeyEnv)
	}
	return v, nil
}

type Agent struct {
	Name      string `toml:"name"`
	Workspace string `toml:"workspace"`
	// Parent optionally nests this agent under a manager/COO agent (max depth 1).
	Parent string `toml:"parent"`
	// InstructionFiles are read from the workspace, in order, and sent as
	// the system prompt when a conversation starts. Missing files are
	// skipped.
	InstructionFiles []string `toml:"instruction_files"`
	// Per-agent provider options; empty uses the [codex]/[claude] values.
	CodexModel       string `toml:"codex_model"`
	Sandbox          string `toml:"sandbox"`
	AntigravityModel string `toml:"antigravity_model"`
	AntigravityMode  string `toml:"antigravity_mode"`
	ClaudeModel      string `toml:"claude_model"`
	PermissionMode   string `toml:"permission_mode"`
	// Per-agent drive-mode overrides; empty falls back to [app.drive], then
	// the agent's and provider's normal settings.
	DriveProvider         string `toml:"drive_provider"`
	DriveCodexModel       string `toml:"drive_codex_model"`
	DriveClaudeModel      string `toml:"drive_claude_model"`
	DriveAntigravityModel string `toml:"drive_antigravity_model"`
}

type Telegram struct {
	Name  string `toml:"name"`
	Agent string `toml:"agent"`
	// TokenEnv names the environment variable holding the bot token.
	TokenEnv string `toml:"token_env"`
	// AllowUsers are the Telegram user IDs allowed to talk to this bot.
	// Everyone else is ignored. Required.
	AllowUsers []int64 `toml:"allow_users"`
}

// Duration parses TOML strings like "15m".
type Duration struct{ time.Duration }

func (d *Duration) UnmarshalText(b []byte) error {
	v, err := time.ParseDuration(string(b))
	d.Duration = v
	return err
}

var DefaultInstructionFiles = []string{"IDENTITY.md", "SOUL.md", "USER.md", "AGENTS.md", "TOOLS.md", "MEMORY.md"}

// Load reads and validates a config file, applying defaults.
func Load(path string) (*Config, error) {
	var c Config
	md, err := toml.DecodeFile(path, &c)
	if err != nil {
		return nil, fmt.Errorf("config %s: %w", path, err)
	}
	if un := md.Undecoded(); len(un) > 0 {
		keys := make([]string, len(un))
		for i, k := range un {
			keys[i] = k.String()
		}
		return nil, fmt.Errorf("config %s: unknown keys: %s", path, strings.Join(keys, ", "))
	}
	c.applyDefaults()
	if err := c.Validate(); err != nil {
		return nil, fmt.Errorf("config %s: %w", path, err)
	}
	return &c, nil
}

func (c *Config) applyDefaults() {
	if c.LogLevel == "" {
		c.LogLevel = "info"
	}
	if len(c.Providers) == 0 {
		c.Providers = []string{"codex", "claude"}
	}
	if c.TurnTimeout.Duration == 0 {
		c.TurnTimeout.Duration = 35 * time.Minute
	}
	if c.AttachmentRetention.Duration == 0 {
		c.AttachmentRetention.Duration = 7 * 24 * time.Hour
	}
	if c.Monitor.BotStaleAfter.Duration == 0 {
		c.Monitor.BotStaleAfter.Duration = 5 * time.Minute
	}
	if c.Monitor.RemindEvery.Duration == 0 {
		c.Monitor.RemindEvery.Duration = 6 * time.Hour
	}
	if c.OpenClawCompat.DefaultAgent == "" {
		c.OpenClawCompat.DefaultAgent = "main"
	}
	if c.Codex.WebSearch == "" {
		c.Codex.WebSearch = "live"
	}
	if c.Ergo.Region == "" {
		c.Ergo.Region = "us-west-2"
	}
	if c.Ergo.Model == "" {
		c.Ergo.Model = "us.amazon.ergo-1.0"
	}
	if c.Claude.AllowedTools == nil {
		c.Claude.AllowedTools = []string{"WebSearch", "WebFetch"}
	}
	if c.APISocket == "" && c.StateDir != "" {
		c.APISocket = filepath.Join(c.StateDir, "ganclaw.sock")
	}
	if c.TTS.Enabled() {
		if c.TTS.Model == "" {
			c.TTS.Model = tts.DefaultModel
		}
		if c.TTS.OutputFormat == "" {
			c.TTS.OutputFormat = tts.DefaultOutputFormat
		}
		if c.TTS.Timeout.Duration == 0 {
			c.TTS.Timeout.Duration = tts.DefaultTimeout
		}
	}
	for i := range c.Agents {
		if c.Agents[i].InstructionFiles == nil {
			c.Agents[i].InstructionFiles = DefaultInstructionFiles
		}
	}
}

// Validate checks structure only; it does not touch the filesystem or
// environment (see Telegram.Token).
func (c *Config) Validate() error {
	var errs []error
	if c.StateDir == "" {
		errs = append(errs, errors.New("state_dir is required"))
	}
	if tz := strings.TrimSpace(c.Timezone); tz != "" {
		if _, err := time.LoadLocation(tz); err != nil {
			errs = append(errs, fmt.Errorf("timezone %q: %w", tz, err))
		}
	}
	for _, p := range c.Providers {
		if !validProvider(p) {
			errs = append(errs, fmt.Errorf("providers: unknown provider %q", p))
		}
	}
	if slices.Contains(c.Providers, "ergo") {
		if !regexp.MustCompile(`^[a-z]{2}(?:-gov)?-[a-z]+-\d+$`).MatchString(c.Ergo.Region) {
			errs = append(errs, errors.New("ergo: region must be an AWS region such as us-west-2"))
		}
		if c.Ergo.Model != "us.amazon.ergo-1.0" && c.Ergo.Model != "global.amazon.ergo-1.0" {
			errs = append(errs, errors.New("ergo: model must be us.amazon.ergo-1.0 or global.amazon.ergo-1.0"))
		}
	}
	if err := c.validateDriveProvider("app.drive: provider", c.App.Drive.Provider); err != nil {
		errs = append(errs, err)
	}
	if c.Antigravity.Mode != "" && c.Antigravity.Mode != "accept-edits" && c.Antigravity.Mode != "plan" && c.Antigravity.Mode != "auto" {
		errs = append(errs, errors.New("antigravity: mode must be accept-edits, plan or auto"))
	}
	if c.Transcribe.WhisperBin != "" && c.Transcribe.Model == "" {
		errs = append(errs, errors.New("transcribe: model is required when whisper_bin is set"))
	}
	agents := map[string]bool{}
	parents := map[string]string{}
	for i, a := range c.Agents {
		if a.AntigravityMode != "" && a.AntigravityMode != "accept-edits" && a.AntigravityMode != "plan" && a.AntigravityMode != "auto" {
			errs = append(errs, fmt.Errorf("agent %q: invalid antigravity_mode", a.Name))
		}
		if err := c.validateDriveProvider(fmt.Sprintf("agent %q: drive_provider", a.Name), a.DriveProvider); err != nil {
			errs = append(errs, err)
		}
		switch {
		case a.Name == "":
			errs = append(errs, fmt.Errorf("agents[%d]: name is required", i))
		case agents[a.Name]:
			errs = append(errs, fmt.Errorf("agents: duplicate name %q", a.Name))
		}
		if a.Workspace == "" {
			errs = append(errs, fmt.Errorf("agent %q: workspace is required", a.Name))
		}
		agents[a.Name] = true
		if a.Name != "" && a.Parent != "" {
			parents[a.Name] = a.Parent
		}
	}
	for _, a := range c.Agents {
		if a.Parent == "" {
			continue
		}
		switch {
		case a.Parent == a.Name:
			errs = append(errs, fmt.Errorf("agent %q: cannot be its own parent", a.Name))
		case !agents[a.Parent]:
			errs = append(errs, fmt.Errorf("agent %q: unknown parent %q", a.Name, a.Parent))
		case parents[a.Parent] != "":
			errs = append(errs, fmt.Errorf("agent %q: parent %q already has a parent (max tree depth is 1)", a.Name, a.Parent))
		}
	}
	bots := map[string]bool{}
	for i, t := range c.Telegram {
		switch {
		case t.Name == "":
			errs = append(errs, fmt.Errorf("telegram[%d]: name is required", i))
		case bots[t.Name]:
			errs = append(errs, fmt.Errorf("telegram: duplicate name %q", t.Name))
		}
		bots[t.Name] = true
		if !agents[t.Agent] {
			errs = append(errs, fmt.Errorf("telegram %q: unknown agent %q", t.Name, t.Agent))
		}
		if t.TokenEnv == "" {
			errs = append(errs, fmt.Errorf("telegram %q: token_env is required", t.Name))
		}
		if len(t.AllowUsers) == 0 {
			errs = append(errs, fmt.Errorf("telegram %q: allow_users is required (bots can run commands; refusing to start an open bot)", t.Name))
		}
	}
	contacts := map[string]bool{}
	for i, ct := range c.Contacts {
		switch {
		case ct.Name == "":
			errs = append(errs, fmt.Errorf("contacts[%d]: name is required", i))
		case contacts[ct.Name]:
			errs = append(errs, fmt.Errorf("contacts: duplicate name %q", ct.Name))
		}
		contacts[ct.Name] = true
		if ct.DefaultBot != "" && !bots[ct.DefaultBot] {
			errs = append(errs, fmt.Errorf("contact %q: unknown default_bot %q", ct.Name, ct.DefaultBot))
		}
	}
	switch c.Codex.WebSearch {
	case "live", "cached", "disabled":
	default:
		errs = append(errs, fmt.Errorf("codex: web_search must be live, cached or disabled, not %q", c.Codex.WebSearch))
	}
	for _, a := range c.Agents {
		switch a.Sandbox {
		case "", "read-only", "workspace-write", "danger-full-access":
		default:
			errs = append(errs, fmt.Errorf("agent %q: sandbox must be read-only, workspace-write or danger-full-access", a.Name))
		}
	}
	servers := map[string]bool{}
	for i, m := range c.MCPServers {
		switch {
		case !validMCPName(m.Name):
			errs = append(errs, fmt.Errorf("mcp_servers[%d]: name must be letters, digits, - or _", i))
		case servers[m.Name]:
			errs = append(errs, fmt.Errorf("mcp_servers: duplicate name %q", m.Name))
		}
		servers[m.Name] = true
		if m.Command == "" {
			errs = append(errs, fmt.Errorf("mcp server %q: command is required", m.Name))
		}
	}
	machines := map[string]bool{}
	for i, m := range c.Machines {
		switch {
		case !validMCPName(m.Name):
			errs = append(errs, fmt.Errorf("machines[%d]: name must be letters, digits, - or _", i))
		case machines[m.Name]:
			errs = append(errs, fmt.Errorf("machines: duplicate name %q", m.Name))
		}
		machines[m.Name] = true
		if m.BrowserServer != "" && !servers[m.BrowserServer] {
			errs = append(errs, fmt.Errorf("machine %q: unknown browser_server %q", m.Name, m.BrowserServer))
		}
		ssh := m.SSH
		if ssh.Host == "" {
			if ssh.Port != 0 || ssh.User != "" || ssh.IdentityFile != "" {
				errs = append(errs, fmt.Errorf("machine %q: ssh.host is required when SSH options are set", m.Name))
			}
			if m.BrowserServer == "" {
				errs = append(errs, fmt.Errorf("machine %q: ssh.host or browser_server is required", m.Name))
			}
		}
		if strings.HasPrefix(ssh.Host, "-") || strings.ContainsAny(ssh.Host, " \t\r\n") {
			errs = append(errs, fmt.Errorf("machine %q: ssh.host must be a hostname, address or SSH alias", m.Name))
		}
		if ssh.Port < 0 || ssh.Port > 65535 {
			errs = append(errs, fmt.Errorf("machine %q: ssh.port must be between 1 and 65535, or 0 for the SSH default", m.Name))
		}
	}
	if n := c.Monitor.Notify; n != "" && !contacts[n] {
		errs = append(errs, fmt.Errorf("monitor: notify contact %q is not defined", n))
	}
	if v := c.Monitor.Via; v != "" && !bots[v] {
		errs = append(errs, fmt.Errorf("monitor: unknown via bot %q", v))
	}
	for i, p := range c.Monitor.Probes {
		if p.Name == "" || p.URL == "" {
			errs = append(errs, fmt.Errorf("monitor.probes[%d]: name and url are required", i))
		}
	}
	if err := c.App.validate(); err != nil {
		errs = append(errs, err)
	}
	if err := c.TTS.validate(); err != nil {
		errs = append(errs, err)
	}
	if n := c.OpenClawCompat.Notify; n != "" && !contacts[n] {
		errs = append(errs, fmt.Errorf("openclaw_compat: notify contact %q is not defined", n))
	}
	return errors.Join(errs...)
}

func (a App) validate() error {
	if !a.Enabled() {
		if a.TLSCert != "" || a.TLSKey != "" || a.PublicURL != "" {
			return errors.New("app: listen is required when other [app] keys are set")
		}
		return nil
	}
	host, _, err := net.SplitHostPort(a.Listen)
	if err != nil {
		return fmt.Errorf("app: listen %q: %w", a.Listen, err)
	}
	if (a.TLSCert == "") != (a.TLSKey == "") {
		return errors.New("app: set both tls_cert and tls_key, or neither")
	}
	if a.TLSCert == "" {
		ip := net.ParseIP(host)
		if host != "localhost" && (ip == nil || !ip.IsLoopback()) {
			return fmt.Errorf("app: listen %q is not a loopback address; set tls_cert and tls_key, or listen on 127.0.0.1 behind a TLS reverse proxy", a.Listen)
		}
	}
	if a.PublicURL != "" {
		u, err := url.Parse(a.PublicURL)
		if err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") {
			return fmt.Errorf("app: public_url %q must be an http(s) URL", a.PublicURL)
		}
	}
	return nil
}

func (t TTS) validate() error {
	if !t.Enabled() {
		if t.APIKeyEnv != "" || t.VoiceID != "" || t.Model != "" || t.OutputFormat != "" || t.Timeout.Duration != 0 {
			return errors.New("tts: provider is required when other [tts] keys are set")
		}
		return nil
	}
	var errs []error
	if t.Provider != tts.ProviderElevenLabs {
		errs = append(errs, fmt.Errorf("tts: unknown provider %q (supported: %s)", t.Provider, tts.ProviderElevenLabs))
	}
	if t.APIKeyEnv == "" {
		errs = append(errs, errors.New("tts: api_key_env is required"))
	}
	if t.VoiceID == "" {
		errs = append(errs, errors.New("tts: voice_id is required"))
	} else if !tts.ValidToken(t.VoiceID) {
		errs = append(errs, errors.New("tts: voice_id must contain only letters, digits, - or _"))
	}
	if t.OutputFormat != "" && !tts.ValidToken(t.OutputFormat) {
		errs = append(errs, errors.New("tts: output_format must contain only letters, digits, - or _"))
	}
	if t.Timeout.Duration < 0 {
		errs = append(errs, errors.New("tts: timeout must not be negative"))
	}
	return errors.Join(errs...)
}

// Contact returns the named contact.
func (c *Config) Contact(name string) (Contact, bool) {
	i := slices.IndexFunc(c.Contacts, func(ct Contact) bool { return ct.Name == name })
	if i < 0 {
		return Contact{}, false
	}
	return c.Contacts[i], true
}

// Agent returns the named agent.
func (c *Config) Agent(name string) (Agent, bool) {
	i := slices.IndexFunc(c.Agents, func(a Agent) bool { return a.Name == name })
	if i < 0 {
		return Agent{}, false
	}
	return c.Agents[i], true
}

// Location returns the configured timezone, or time.Local when unset.
func (c *Config) Location() *time.Location {
	if tz := strings.TrimSpace(c.Timezone); tz != "" {
		if loc, err := time.LoadLocation(tz); err == nil {
			return loc
		}
	}
	return time.Local
}

// Token reads the bot token from its environment variable.
func (t Telegram) Token(getenv func(string) string) (string, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	v := strings.TrimSpace(getenv(t.TokenEnv))
	if v == "" {
		return "", fmt.Errorf("telegram %q: environment variable %s is empty", t.Name, t.TokenEnv)
	}
	return v, nil
}

func validProvider(p string) bool {
	return p == "codex" || p == "claude" || p == "antigravity" || p == "ergo"
}

func (c *Config) validateDriveProvider(field, p string) error {
	if p == "" {
		return nil
	}
	if !validProvider(p) {
		return fmt.Errorf("%s: unknown provider %q", field, p)
	}
	if len(c.Providers) > 0 && !slices.Contains(c.Providers, p) {
		return fmt.Errorf("%s %q is not in providers", field, p)
	}
	return nil
}

func validMCPName(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if !(r == '-' || r == '_' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9') {
			return false
		}
	}
	return true
}
