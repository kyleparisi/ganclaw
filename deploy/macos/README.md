# Connecting a Mac

`setup-mac.sh` connects a Mac to the ganclaw server over one SSH reverse
tunnel. It always carries an agent Chrome, and can also carry the Mac's SSH
login ([below](#add-mac-command-access-to-the-same-tunnel)).

## Agent Chrome

Some agent work needs a browser that is logged in to your accounts (for
example Instagram), from your own network rather than a datacenter IP.
ganclaw's `chrome` MCP server can drive a Chrome running on a Mac through an
SSH reverse tunnel:

```
Mac:     agent Chrome (own profile, remote debugging on 127.0.0.1:9333)
            │ ssh -R 127.0.0.1:9223 → 127.0.0.1:9333   (launchd keeps it up)
server:  127.0.0.1:9223  ← firewalled to the ganclaw service user
            │
         chrome MCP server (Playwright over CDP) → agents
```

### Mac

```sh
./setup-mac.sh ganclaw-user@your-server
```

It creates a separate Chrome profile (Chrome refuses remote debugging on your
everyday profile), an SSH key used only for the tunnel, and two launchd
agents that restart Chrome and the tunnel automatically. It prints an
`authorized_keys` line for the server (below) and waits for you to add it
before starting the tunnel. Log in to the sites your agents need in the
Chrome window it opens.

Rerunning the script keeps the profile, key and ports from the last run.

### Server

1. Add the `authorized_keys` line the script prints to the service user's
   `~/.ssh/authorized_keys`. It permits only the reverse tunnel.
2. Restrict the tunnel port to the service user, or any local user could
   drive your logged-in browser. With ufw, add before the
   `-A ufw-before-output -o lo -j ACCEPT` line in `/etc/ufw/before.rules`:

   ```
   -A ufw-before-output -o lo -p tcp --dport 9223 -m owner ! --uid-owner ganclaw -j REJECT --reject-with tcp-reset
   ```

   then `sudo ufw reload`.
3. Add the MCP server to `ganclaw.toml`:

   ```toml
   [[mcp_servers]]
   name = "chrome"
   command = "/usr/local/lib/ganclaw/node/bin/node"
   args = ["/usr/local/lib/ganclaw/playwright-mcp/node_modules/@playwright/mcp/cli.js", "--cdp-endpoint", "http://127.0.0.1:9223"]
   description = "Your own Chrome, logged in to your accounts. Use only for tasks that need those logins; offline when the Mac is off."
   ```

When the Mac is off, the `chrome` tools fail fast with a clear error and
agents report it.

## Add Mac command access to the same tunnel

Pass a third argument to forward the Mac's SSH service alongside Chrome:

```sh
./setup-mac.sh ganclaw-user@your-server 9223 2223
```

When it pauses, replace the earlier ganclaw tunnel line in the
server's `authorized_keys` with the one it prints, which also permits the SSH
port. Later reruns keep the SSH forward; pass `none` as the third argument to
remove it.

On the Mac, enable **System Settings > General > Sharing > Remote Login** and
allow only the intended Mac user. The tunnel key only authenticates the Mac to
the server; command access requires a separate key in the other direction.
Generate that key as the ganclaw service user on the server, and install its
public key in the Mac user's `~/.ssh/authorized_keys`. Keep host key checking
enabled and verify the Mac host key fingerprint during the initial connection.

Port 2223 exposes the Mac's SSH login to everyone on the server, so restrict
it to the service user with the same firewall rule as the Chrome port,
replacing 9223 with 2223. Then, as that user:

```sh
ssh -i /path/to/mac_access_key -p 2223 mac-user@127.0.0.1 'sw_vers'
scp -i /path/to/mac_access_key -P 2223 ./input.txt mac-user@127.0.0.1:~/input.txt
```

Agents with shell execution can invoke SSH for commands, builds, and transfers;
no additional MCP server is needed for those operations. Xcode, signing, and
repository setup still happen on the Mac. Both Chrome and command access share
one outbound tunnel connection, and both go offline if it disconnects or if
the server refuses either port (for example because something else holds
it); `~/Library/Logs/ganclaw/tunnel.log` then shows
`remote port forwarding failed`. These
launch agents run in the logged-in user's session; keep the Mac awake for
unattended work.

## Add native macOS desktop control to the same tunnel

Pass a fourth argument to build, start, and forward `GanclawDesktop.app`
(the native Swift Accessibility + ScreenCaptureKit + CGEvent helper in
`apps/mac-desktop/`) alongside Chrome and SSH:

```sh
./setup-mac.sh ganclaw-user@your-server 9223 2223 9444
```

(Pass `none` as the third argument if you want desktop control without SSH.)

1. Replace the server's `authorized_keys` line with the printed line, which
   adds `permitlisten="127.0.0.1:9444"`.
2. Firewall port `9444` to the ganclaw service user in `/etc/ufw/before.rules`
   (same rule as port `9223`, replacing `9223` with `9444`), then `sudo ufw reload`.
3. On the Mac, grant permissions to
   `~/Library/Application Support/ganclaw/GanclawDesktop.app` (you can also use
   the Ganclaw Desktop menu bar icon to check status, jump to each pane, or
   pause/resume control at any time):
   - **System Settings > Privacy & Security > Accessibility**
   - **System Settings > Privacy & Security > Screen & System Audio Recording**
4. Copy the generated bearer token from
   `~/Library/Application Support/ganclaw/desktop.token` to the server (e.g.
   `/etc/ganclaw/desktop.token`, owned by the ganclaw service user, mode `0600`;
   never put tokens inside `ganclaw.toml`).
5. Add the MCP server to `ganclaw.toml`:

   ```toml
   [[mcp_servers]]
   name = "desktop"
   command = "/usr/local/lib/ganclaw/ganclaw"
   args = ["desktop-mcp", "-url", "http://127.0.0.1:9444", "-token-file", "/etc/ganclaw/desktop.token"]
   tool_timeout_sec = 180
   description = "Native macOS desktop automation (Accessibility tree, ScreenCaptureKit screenshots, batched clicks/typing, and fast local desktop_task runner). Offline when the Mac is off."
   ```

By default `GanclawDesktop.app` binds only to `127.0.0.1`, requires the bearer
token on all action/capture endpoints, blocks capture and typing when password
managers or secure password fields (`AXSecureTextField`) are focused, and can
be paused with one click from the menu bar.

### Optional: Fast local `desktop_task` runner (ChatGPT Codex or API key)

For low-latency multi-step GUI control (eliminating per-click server round-trips),
`GanclawDesktop.app` runs an autonomous local observe-decide-act loop via both
the `⌥Space` floating bar and the `desktop_task` MCP tool.

**Option A — Zero API key with your ChatGPT subscription (local Codex):**
If `codex` is installed on the Mac (standalone CLI, Homebrew, or bundled inside
`/Applications/ChatGPT.app`) and signed in with your ChatGPT account,
`GanclawDesktop.app` automatically uses a warm local `codex app-server --stdio`
process whenever no `runner.key` is present (or pass
`GANCLAW_RUNNER_BACKEND=codex` to prefer it even if `runner.key` exists; set
`GANCLAW_CODEX_MODEL` to pin a specific vision model).

**Option B — API key or local Ollama/MLX endpoint:**
`GanclawDesktop.app` also talks directly from the Mac to any OpenAI-compatible
chat completions endpoint (HTTPS required for remote endpoints; plain HTTP is
allowed only for loopback), defaulting to **Gemini 2.5 Flash-Lite**
(`gemini-2.5-flash-lite` with reasoning disabled for minimum latency).

Note that `desktop_task` sends Accessibility trees and screenshots of the target
window directly from the Mac to the configured model provider. Sensitive apps
(password managers), `AXSecureTextField` values, and all actions remain subject
to `GanclawDesktop.app`'s guardrails and one-click Pause switch.

To enable it without recording your API key in shell history (copy the key to
your clipboard first):

```sh
mkdir -p "$HOME/Library/Application Support/ganclaw"
(umask 077 && pbpaste > "$HOME/Library/Application Support/ganclaw/runner.key")
./setup-mac.sh ganclaw-user@your-server 9223 2223 9444
```

To use a different OpenAI-compatible provider (e.g. OpenAI `gpt-5.4-nano`,
OpenRouter, or a local MLX/Ollama server on `http://127.0.0.1:8000/v1/chat/completions`),
set `GANCLAW_RUNNER_URL` and `GANCLAW_RUNNER_MODEL` when running `setup-mac.sh`
(values are persisted in `tunnel.conf`; pass `default` to reset, and local
loopback URLs work without `runner.key`). Keep `tool_timeout_sec = 180` on the
`[[mcp_servers]]` entry so multi-step tasks have headroom beyond the default 60s
tool timeout.

### Floating command bar, local voice & Gemini Live

Press **`⌥Space`** anywhere on the Mac (or click **Show Command Bar** in the
Ganclaw Desktop menu bar icon) to open the floating command bar directly on the
Mac with zero server round-trip:

- **Tier 0 (instant, ~15–110 ms, $0, offline):** typed or spoken commands like
  `scroll down`, `a little more`, `open Chrome`, `go back`, `new tab`,
  `press cmd+l`, `type ...`, and `click <label>` (resolved via Apple Vision
  on-device Neural Engine OCR) execute locally without calling any LLM.
- **Mic button (on-device Apple Speech):** requires Apple's on-device speech
  recognition model (never silently falls back to cloud dictation) and
  immediately runs Tier 0 (or falls back to `desktop_task`).
- **Live button (Gemini Live voice + 1 fps screen sharing):** opens a direct
  WebSocket from the Mac to Google's Gemini Live API (default `gemini-4-live`,
  override with `GANCLAW_LIVE_MODEL`), streaming 16 kHz mic audio and
  changed-only window screenshots while executing `desktop` tool calls locally
  with voice replies and barge-in interruption. Closing the bar (`Esc`/`✕`) or
  clicking **Pause** immediately stops mic and screen streaming; when a
  sensitive app (password manager) is visible, screen frames and input are
  blocked (mic audio stays live until you click **Stop** or **Pause**).
