#!/bin/bash
# Connects a Mac to the ganclaw server:
#   - an "agent Chrome" for ganclaw's `chrome` MCP server: a separate Chrome
#     profile with remote debugging on 127.0.0.1:9333 (Chrome refuses remote
#     debugging on your everyday profile)
#   - one SSH reverse tunnel so the server reaches it on
#     127.0.0.1:<remote_port> (default 9223), and optionally:
#       - the Mac's SSH login on 127.0.0.1:<remote_ssh_port>
#       - the GanclawDesktop native UI helper on 127.0.0.1:<remote_desktop_port>
# All run as launchd agents and restart automatically.
#
# Usage: ./setup-mac.sh user@ganclaw-server [remote_port] [remote_ssh_port|none] [remote_desktop_port|none]
# Ports given on an earlier run are remembered; pass "none" to drop an optional
# forward. The script prints an authorized_keys line for the server and starts
# the tunnel once you have added it. Then log in to the sites your agents need
# in the Chrome window that opens.
set -euo pipefail

SERVER="${1:?usage: $0 user@server [remote_port] [remote_ssh_port|none] [remote_desktop_port|none]}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE="$HOME/Library/Application Support/ganclaw"
CONF="$STATE/tunnel.conf"
ENV_RUNNER_URL="${GANCLAW_RUNNER_URL:-}"
ENV_RUNNER_MODEL="${GANCLAW_RUNNER_MODEL:-}"
ENV_LIVE_MODEL="${GANCLAW_LIVE_MODEL:-}"
ENV_RUNNER_BACKEND="${GANCLAW_RUNNER_BACKEND:-}"
ENV_CODEX_MODEL="${GANCLAW_CODEX_MODEL:-}"
REMOTE_PORT="" REMOTE_SSH_PORT="" REMOTE_DESKTOP_PORT=""
SAVED_RUNNER_URL="" SAVED_RUNNER_MODEL="" SAVED_LIVE_MODEL="" SAVED_RUNNER_BACKEND="" SAVED_CODEX_MODEL=""
# shellcheck source=/dev/null
[ -f "$CONF" ] && . "$CONF"
RUNNER_URL="${ENV_RUNNER_URL:-$SAVED_RUNNER_URL}"
[ "$RUNNER_URL" = default ] && RUNNER_URL=""
RUNNER_MODEL="${ENV_RUNNER_MODEL:-$SAVED_RUNNER_MODEL}"
[ "$RUNNER_MODEL" = default ] && RUNNER_MODEL=""
LIVE_MODEL="${ENV_LIVE_MODEL:-$SAVED_LIVE_MODEL}"
[ "$LIVE_MODEL" = default ] && LIVE_MODEL=""
RUNNER_BACKEND="${ENV_RUNNER_BACKEND:-$SAVED_RUNNER_BACKEND}"
[ "$RUNNER_BACKEND" = default ] && RUNNER_BACKEND=""
CODEX_MODEL="${ENV_CODEX_MODEL:-$SAVED_CODEX_MODEL}"
[ "$CODEX_MODEL" = default ] && CODEX_MODEL=""
if [ -n "$RUNNER_URL" ]; then
  case "$RUNNER_URL" in
    *[\<\>\&\"\'@[:space:]]*) echo "GANCLAW_RUNNER_URL contains unsupported characters or whitespace" >&2; exit 1 ;;
    https://*|http://127.0.0.1[:/]*|http://127.0.0.1|http://localhost[:/]*|http://localhost|http://\[::1\][:/]*|http://\[::1\]) ;;
    *) echo "GANCLAW_RUNNER_URL must use https:// (plain http:// is allowed only for loopback)" >&2; exit 1 ;;
  esac
fi
if [ -n "$RUNNER_MODEL" ]; then
  case "$RUNNER_MODEL" in
    *[\<\>\&\"\'[:space:]]*) echo "GANCLAW_RUNNER_MODEL contains unsupported characters or whitespace" >&2; exit 1 ;;
  esac
fi
if [ -n "$LIVE_MODEL" ]; then
  case "$LIVE_MODEL" in
    *[\<\>\&\"\'[:space:]]*) echo "GANCLAW_LIVE_MODEL contains unsupported characters or whitespace" >&2; exit 1 ;;
  esac
fi
if [ -n "$RUNNER_BACKEND" ]; then
  case "$RUNNER_BACKEND" in
    auto|codex|http) ;;
    *) echo "GANCLAW_RUNNER_BACKEND must be auto, codex, or http" >&2; exit 1 ;;
  esac
fi
if [ -n "$CODEX_MODEL" ]; then
  case "$CODEX_MODEL" in
    *[\<\>\&\"\'[:space:]]*) echo "GANCLAW_CODEX_MODEL contains unsupported characters or whitespace" >&2; exit 1 ;;
  esac
fi
REMOTE_PORT="${2:-${REMOTE_PORT:-9223}}"
# Optional: carry Mac Remote Login over the same SSH connection.
REMOTE_SSH_PORT="${3:-$REMOTE_SSH_PORT}"
[ "$REMOTE_SSH_PORT" = none ] && REMOTE_SSH_PORT=""
# Optional: carry GanclawDesktop native macOS UI helper over the same SSH connection.
REMOTE_DESKTOP_PORT="${4:-$REMOTE_DESKTOP_PORT}"
[ "$REMOTE_DESKTOP_PORT" = none ] && REMOTE_DESKTOP_PORT=""

valid_port() { [[ $1 =~ ^[1-9][0-9]{3,4}$ ]] && (( $1 <= 65535 )); }
valid_port "$REMOTE_PORT" || { echo "remote_port must be between 1024 and 65535" >&2; exit 1; }
SSH_FORWARD_XML=""
SSH_PERMIT_LISTEN=""
if [ -n "$REMOTE_SSH_PORT" ]; then
  if ! valid_port "$REMOTE_SSH_PORT" || [ "$REMOTE_SSH_PORT" = "$REMOTE_PORT" ]; then
    echo "remote_ssh_port must be a distinct port between 1024 and 65535" >&2
    exit 1
  fi
  SSH_FORWARD_XML="<string>-R</string><string>127.0.0.1:$REMOTE_SSH_PORT:127.0.0.1:22</string>"
  SSH_PERMIT_LISTEN=",permitlisten=\"127.0.0.1:$REMOTE_SSH_PORT\""
fi
# Not Chrome's usual 9222: other tools (or another Chrome) often hold it, and
# Chrome then silently listens on [::1] instead of 127.0.0.1.
LOCAL_PORT="${GANCLAW_CHROME_PORT:-9333}"
LOCAL_DESKTOP_PORT="${GANCLAW_DESKTOP_PORT:-9444}"
DESKTOP_FORWARD_XML=""
DESKTOP_PERMIT_LISTEN=""
if [ -n "$REMOTE_DESKTOP_PORT" ]; then
  if ! valid_port "$REMOTE_DESKTOP_PORT" \
     || [ "$REMOTE_DESKTOP_PORT" = "$REMOTE_PORT" ] \
     || [ "$REMOTE_DESKTOP_PORT" = "$REMOTE_SSH_PORT" ]; then
    echo "remote_desktop_port must be a distinct port between 1024 and 65535" >&2
    exit 1
  fi
  if ! valid_port "$LOCAL_DESKTOP_PORT" || [ "$LOCAL_DESKTOP_PORT" = "$LOCAL_PORT" ]; then
    echo "GANCLAW_DESKTOP_PORT must be a distinct port between 1024 and 65535" >&2
    exit 1
  fi
  DESKTOP_FORWARD_XML="<string>-R</string><string>127.0.0.1:$REMOTE_DESKTOP_PORT:127.0.0.1:$LOCAL_DESKTOP_PORT</string>"
  DESKTOP_PERMIT_LISTEN=",permitlisten=\"127.0.0.1:$REMOTE_DESKTOP_PORT\""
fi

CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
PROFILE="$HOME/Library/Application Support/ganclaw-agent-chrome"
# launchd jobs may be denied access to ~/.ssh by macOS privacy controls
# ("Load key ...: Operation not permitted"), so the tunnel's key and
# known_hosts live under Application Support instead (STATE, above).
KEY="$STATE/tunnel_key"
KNOWN_HOSTS="$STATE/known_hosts"
DESKTOP_APP="$STATE/GanclawDesktop.app"
DESKTOP_BIN="$DESKTOP_APP/Contents/MacOS/GanclawDesktop"
DESKTOP_TOKEN="$STATE/desktop.token"
RUNNER_KEY="$STATE/runner.key"
AGENTS="$HOME/Library/LaunchAgents"
LOGS="$HOME/Library/Logs/ganclaw"

[ -x "$CHROME" ] || { echo "Google Chrome not found at $CHROME" >&2; exit 1; }
mkdir -p "$PROFILE" "$AGENTS" "$LOGS" "$STATE"
chmod 700 "$STATE"

# Build GanclawDesktop.app before touching tunnel plists or tunnel.conf so a
# missing Swift toolchain or build failure never leaves a half-configured setup.
if [ -n "$REMOTE_DESKTOP_PORT" ]; then
  DESKTOP_SRC_DIR="$SCRIPT_DIR/../../apps/mac-desktop"
  DESKTOP_BUILD="$DESKTOP_SRC_DIR/build-app.sh"
  needs_desktop_build=0
  if [ "${GANCLAW_REBUILD_DESKTOP:-0}" = "1" ] || [ ! -x "$DESKTOP_BIN" ]; then
    needs_desktop_build=1
  elif [ -d "$DESKTOP_SRC_DIR/Sources" ] && [ -n "$(find "$DESKTOP_SRC_DIR/Sources" "$DESKTOP_SRC_DIR/Package.swift" -newer "$DESKTOP_BIN" -print -quit 2>/dev/null)" ]; then
    needs_desktop_build=1
  fi
  if [ "$needs_desktop_build" = "1" ] && [ -x "$DESKTOP_BUILD" ]; then
    # Stop any running helper before replacing the signed app bundle.
    launchctl bootout "gui/$UID/dev.ganclaw.desktop" 2>/dev/null || true
    for _ in $(seq 1 40); do
      launchctl print "gui/$UID/dev.ganclaw.desktop" >/dev/null 2>&1 || break
      sleep 0.5
    done
    "$DESKTOP_BUILD" "$STATE"
  fi
  if [ ! -x "$DESKTOP_BIN" ]; then
    echo "GanclawDesktop.app not found at $DESKTOP_APP. Run apps/mac-desktop/build-app.sh first." >&2
    exit 1
  fi
fi

# Keep the key from an earlier run (under its older names) so the server's
# authorized_keys still matches.
for old in "$STATE/chrome_tunnel_key" "$HOME/.ssh/ganclaw_chrome_tunnel"; do
  if [ ! -f "$KEY" ] && [ -f "$old" ]; then
    cp -p "$old" "$KEY" && cp -p "$old.pub" "$KEY.pub" && rm -f "$old" "$old.pub"
  fi
done
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "ganclaw-tunnel" -f "$KEY"
chmod 600 "$KEY"
printf "REMOTE_PORT=%s\nREMOTE_SSH_PORT=%s\nREMOTE_DESKTOP_PORT=%s\nSAVED_RUNNER_URL='%s'\nSAVED_RUNNER_MODEL='%s'\nSAVED_LIVE_MODEL='%s'\nSAVED_RUNNER_BACKEND='%s'\nSAVED_CODEX_MODEL='%s'\n" \
  "$REMOTE_PORT" "$REMOTE_SSH_PORT" "$REMOTE_DESKTOP_PORT" "$RUNNER_URL" "$RUNNER_MODEL" "$LIVE_MODEL" "$RUNNER_BACKEND" "$CODEX_MODEL" > "$CONF"

cat > "$AGENTS/dev.ganclaw.agent-chrome.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.ganclaw.agent-chrome</string>
  <key>ProgramArguments</key>
  <array>
    <string>$CHROME</string>
    <string>--user-data-dir=$PROFILE</string>
    <string>--remote-debugging-port=$LOCAL_PORT</string>
    <string>--no-first-run</string>
    <string>--no-default-browser-check</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardErrorPath</key><string>$LOGS/agent-chrome.log</string>
</dict>
</plist>
EOF

cat > "$AGENTS/dev.ganclaw.tunnel.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.ganclaw.tunnel</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-N</string>
    <string>-T</string>
    <string>-i</string><string>$KEY</string>
    <string>-o</string><string>IdentitiesOnly=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=30</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-o</string><string>StrictHostKeyChecking=accept-new</string>
    <string>-o</string><string>UserKnownHostsFile=$KNOWN_HOSTS</string>
    <string>-R</string><string>127.0.0.1:$REMOTE_PORT:127.0.0.1:$LOCAL_PORT</string>
    $SSH_FORWARD_XML
    $DESKTOP_FORWARD_XML
    <string>$SERVER</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardErrorPath</key><string>$LOGS/tunnel.log</string>
</dict>
</plist>
EOF

# Stop the old agent Chrome first so its port is free, then make sure no
# other process (possibly another user's) holds the port.
launchctl bootout "gui/$UID/dev.ganclaw.agent-chrome" 2>/dev/null || true
for _ in $(seq 1 40); do
  launchctl print "gui/$UID/dev.ganclaw.agent-chrome" >/dev/null 2>&1 || break
  sleep 0.5
done
if nc -z 127.0.0.1 "$LOCAL_PORT" 2>/dev/null || nc -z ::1 "$LOCAL_PORT" 2>/dev/null; then
  echo "Port $LOCAL_PORT is already in use on this Mac (see: sudo lsof -nP -iTCP:$LOCAL_PORT -sTCP:LISTEN)." >&2
  echo "Pick another with GANCLAW_CHROME_PORT=<port> $0 $*" >&2
  exit 1
fi

start_agent() {
  local label=$1 plist="$AGENTS/$1.plist"
  plutil -lint -s "$plist"
  launchctl bootout "gui/$UID/$label" 2>/dev/null || true
  # bootout returns before the job (and e.g. Chrome) has fully exited;
  # bootstrapping too early fails with "5: Input/output error".
  for _ in $(seq 1 40); do
    launchctl print "gui/$UID/$label" >/dev/null 2>&1 || break
    sleep 0.5
  done
  launchctl bootstrap "gui/$UID" "$plist"
}

start_agent dev.ganclaw.agent-chrome

if [ -n "$REMOTE_DESKTOP_PORT" ]; then
  if [ ! -f "$DESKTOP_TOKEN" ]; then
    (umask 077 && openssl rand -hex 32 > "$DESKTOP_TOKEN")
  fi
  chmod 600 "$DESKTOP_TOKEN"

  launchctl bootout "gui/$UID/dev.ganclaw.desktop" 2>/dev/null || true
  for _ in $(seq 1 40); do
    launchctl print "gui/$UID/dev.ganclaw.desktop" >/dev/null 2>&1 || break
    sleep 0.5
  done
  if nc -z 127.0.0.1 "$LOCAL_DESKTOP_PORT" 2>/dev/null || nc -z ::1 "$LOCAL_DESKTOP_PORT" 2>/dev/null; then
    echo "Port $LOCAL_DESKTOP_PORT is already in use on this Mac (see: sudo lsof -nP -iTCP:$LOCAL_DESKTOP_PORT -sTCP:LISTEN)." >&2
    echo "Pick another with GANCLAW_DESKTOP_PORT=<port> $0 $*" >&2
    exit 1
  fi

  RUNNER_ARGS_XML=""
  if [ -f "$RUNNER_KEY" ]; then
    chmod 600 "$RUNNER_KEY"
    RUNNER_ARGS_XML="${RUNNER_ARGS_XML}
    <string>--runner-key-file</string><string>$RUNNER_KEY</string>"
  fi
  if [ -n "$RUNNER_URL" ]; then
    RUNNER_ARGS_XML="${RUNNER_ARGS_XML}
    <string>--runner-url</string><string>$RUNNER_URL</string>"
  fi
  if [ -n "$RUNNER_MODEL" ]; then
    RUNNER_ARGS_XML="${RUNNER_ARGS_XML}
    <string>--runner-model</string><string>$RUNNER_MODEL</string>"
  fi
  if [ -n "$LIVE_MODEL" ]; then
    RUNNER_ARGS_XML="${RUNNER_ARGS_XML}
    <string>--live-model</string><string>$LIVE_MODEL</string>"
  fi
  if [ -n "$RUNNER_BACKEND" ]; then
    RUNNER_ARGS_XML="${RUNNER_ARGS_XML}
    <string>--runner-backend</string><string>$RUNNER_BACKEND</string>"
  fi
  if [ -n "$CODEX_MODEL" ]; then
    RUNNER_ARGS_XML="${RUNNER_ARGS_XML}
    <string>--codex-model</string><string>$CODEX_MODEL</string>"
  fi

  cat > "$AGENTS/dev.ganclaw.desktop.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.ganclaw.desktop</string>
  <key>ProgramArguments</key>
  <array>
    <string>$DESKTOP_BIN</string>
    <string>--port</string><string>$LOCAL_DESKTOP_PORT</string>
    <string>--token-file</string><string>$DESKTOP_TOKEN</string>$RUNNER_ARGS_XML
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardErrorPath</key><string>$LOGS/desktop.log</string>
</dict>
</plist>
EOF
  start_agent dev.ganclaw.desktop
else
  launchctl bootout "gui/$UID/dev.ganclaw.desktop" 2>/dev/null || true
  rm -f "$AGENTS/dev.ganclaw.desktop.plist"
fi

cat <<EOF

On the server, put this line in the ssh user's ~/.ssh/authorized_keys,
replacing any earlier ganclaw tunnel line. It allows only these
reverse forwards, no shell:

restrict,port-forwarding,permitlisten="127.0.0.1:$REMOTE_PORT"$SSH_PERMIT_LISTEN$DESKTOP_PERMIT_LISTEN,command="/bin/false" $(cat "$KEY.pub")

EOF
# The tunnel exits if the server refuses any forward, so start it only once
# the server accepts them all.
if [ -t 0 ]; then read -r -p "Press Enter once the line is on the server... " _; fi
# Remove the tunnel job from before it was renamed; it holds the same ports.
launchctl bootout "gui/$UID/dev.ganclaw.chrome-tunnel" 2>/dev/null || true
rm -f "$AGENTS/dev.ganclaw.chrome-tunnel.plist"
start_agent dev.ganclaw.tunnel

cat <<EOF

Agent Chrome and tunnel are running (launchd: dev.ganclaw.agent-chrome,
dev.ganclaw.tunnel; logs in $LOGS). In the Chrome window that
opened, log in to the sites your agents need.
EOF

if [ -n "$REMOTE_SSH_PORT" ]; then
  nc -z 127.0.0.1 22 2>/dev/null || echo "
Warning: nothing listens on 127.0.0.1:22. Enable Remote Login (below)."
  cat <<EOF

Mac command access is forwarded to server port $REMOTE_SSH_PORT. It exposes
this Mac's SSH login to the server, so firewall that port to the ganclaw
service user like the Chrome port (see README.md).

1. Enable Remote Login in System Settings > General > Sharing.
2. Install a separate server-to-Mac SSH key, then from the server run:

   ssh -p $REMOTE_SSH_PORT <mac-user>@127.0.0.1
EOF
fi

if [ -n "$REMOTE_DESKTOP_PORT" ]; then
  cat <<EOF

GanclawDesktop is running (launchd: dev.ganclaw.desktop; local port
$LOCAL_DESKTOP_PORT -> server port $REMOTE_DESKTOP_PORT).

1. Grant macOS permissions to $DESKTOP_APP (or click the Ganclaw Desktop
   menu bar icon to open each pane):
   - System Settings > Privacy & Security > Accessibility
   - System Settings > Privacy & Security > Screen & System Audio Recording
2. Firewall server port $REMOTE_DESKTOP_PORT to the ganclaw service user (see README.md).
3. Copy $DESKTOP_TOKEN to the server (e.g. /etc/ganclaw/desktop.token,
   owned by the ganclaw user, mode 0600) and add an [[mcp_servers]] entry calling:
   /usr/local/lib/ganclaw/ganclaw desktop-mcp -url http://127.0.0.1:$REMOTE_DESKTOP_PORT -token-file /etc/ganclaw/desktop.token
   (Set tool_timeout_sec = 180 on the [[mcp_servers]] entry if using desktop_task.)
4. Optional (fast local desktop_task runner, defaults to Gemini 2.5 Flash-Lite):
   Put an API key in $RUNNER_KEY (mode 0600) and re-run setup-mac.sh. Override
   with GANCLAW_RUNNER_URL / GANCLAW_RUNNER_MODEL (persisted in tunnel.conf;
   pass "default" to clear back to Gemini 2.5 Flash-Lite).
EOF
fi
