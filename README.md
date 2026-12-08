# ganclaw

A small, self-hosted chat gateway for coding agents. ganclaw connects
Telegram bots to agents that run as local CLI subprocesses —
[Codex](https://github.com/openai/codex) and
[Claude Code](https://docs.claude.com/en/docs/claude-code) — using each CLI's
own subscription login. No API keys are needed.

One Go binary, one SQLite file, one long-lived `codex app-server` shared by
every agent. Idle, it uses about 20 MB.

## Features

- **Agents on subscription logins.** Codex is driven over its app-server
  JSON-RPC protocol; Claude Code (`claude -p`) is the fallback. When a
  provider hits a usage or rate limit, ganclaw skips it until the limit
  resets (it reads the exact reset time) and uses the next one.
- **Telegram bots**, each bound to an agent and restricted to an allowlist of
  users. Replies stream into the chat, with the agents' Markdown rendered.
  Photos, documents, albums and voice notes are passed to the agent; voice
  notes can be transcribed locally with
  [whisper.cpp](https://github.com/ggml-org/whisper.cpp). Agents send files
  back by putting `MEDIA: /path/to/file` on a line of their reply.
- **A native iOS app** ([apps/ios](apps/ios)) over the app channel: HTTPS
  plus a WebSocket for live replies, one thread per agent, attachments,
  reply buttons for approvals (`BUTTONS: Approve | Not now`), scheduled-job
  runs and a hands-free drive mode. Phones pair with a one-time code.
  A native macOS app (the `GanclawMac` target) shares its model and
  networking, with a sidebar-and-thread window.
- **Commands:** `/new` (or `/reset`) to clear the conversation, `/stop`, `/status`, `/help`, shown in Telegram's
  command menu.
- **Conversations** persist per chat (the CLIs keep the history; ganclaw maps
  chats to their session IDs). Messages in a chat run one at a time.
- **Agent tools via MCP.** Any stdio MCP server (for example a Playwright
  browser) is given to every agent, and ganclaw adds its own tools so agents
  can message people (`send_message`), ask another agent (`ask_agent`), run a
  read-only cross-model code review on a pinned provider (`cross_review`), hand
  work to one (`hand_off`), see who's available (`list_agents`), read recent
  app messages (`last_message`), schedule persisted one-shot checkbacks
  (`schedule_followup`, `list_followups`, `cancel_followup`) when waiting on
  CI, builds, or external work, and—when agents are nested under a manager
  agent with `parent = "<manager>"` (max depth 1)—manage direct reports
  conversationally (`team_status`, `send_to_report`, `mark_report_read`,
  `set_report_ignored`).
- **A local API and CLI** for schedulers and scripts (cron, systemd timers,
  [Dagu](https://github.com/dagu-org/dagu), …): send a message or run an agent,
  optionally delivering its reply to a chat. Idempotency keys make retries
  safe.
- **Health checks and alerts** that use no AI, including when the gateway
  itself is down.
- **OpenClaw compatibility**: scripts that call `openclaw message send` /
  `openclaw agent` / `openclaw system event` can point at ganclaw unchanged.

## How it works

```
Telegram ─┐                                     ┌─ codex app-server (JSON-RPC, one process)
          ├─ router (one turn per chat) ─ chain ─┤
local API ┘        │                             └─ claude -p (per turn)
 (Unix socket)   SQLite                               │
                 sessions                     MCP servers (browser, ganclaw tools, …)
```

Each agent is a working directory (its *workspace*) plus instruction files
from that directory (`IDENTITY.md`, `SOUL.md`, `USER.md`, `AGENTS.md`,
`TOOLS.md`, `MEMORY.md` by default) that become its system prompt. See
[Creating an agent](#creating-an-agent) to set one up from the starter
templates.

## Requirements

- Linux (the systemd units and Codex's sandbox assume it; development works on
  macOS).
- Go 1.27+ to build.
- The `codex` CLI and/or the `claude` CLI, logged in with your subscription.
- Codex's sandbox needs [bubblewrap](https://github.com/containers/bubblewrap)
  (`apt install bubblewrap`) unless agents run with `sandbox = "danger-full-access"`.
- Optional: `ffmpeg` and whisper.cpp's `whisper-cli` for voice notes; Node.js
  and `@playwright/mcp` for a browser.

## Quick start

```sh
go build -o ganclaw ./cmd/ganclaw
cp ganclaw.example.toml ganclaw.toml   # edit it
```

Log the CLIs in, each with its own state directory so the bots don't share
your personal setup:

```sh
CODEX_HOME=/var/lib/ganclaw/codex codex login --device-auth
claude setup-token        # prints a long-lived token for CLAUDE_CODE_OAUTH_TOKEN
```

Create a bot with [@BotFather](https://t.me/BotFather), then:

```sh
export GANCLAW_TELEGRAM_ASSISTANT_TOKEN=...   # named by token_env in the config
export CLAUDE_CODE_OAUTH_TOKEN=...
./ganclaw health -config ganclaw.toml         # check logins and limits
./ganclaw serve -config ganclaw.toml
```

Message your bot. If you're not in `allow_users` yet, ganclaw logs your
Telegram user ID when it ignores you.

## Antigravity CLI provider

Install and sign in to the [Antigravity CLI](https://antigravity.google/docs/install?tab=cli) as the user running ganclaw, then add `"antigravity"` to `providers`. Configure `[antigravity]` with `bin`, optional `model`, and `mode` (`accept-edits`, `auto`, or `plan`); the default is `accept-edits`. The CLI must support ACP (tested with 1.5.14). Per-agent `antigravity_model` and `antigravity_mode` can override the global settings.

Ganclaw passes configured MCP servers and agent instructions directly to each ACP session. Antigravity may also start MCP servers and load customizations from its own workspace and account configuration, even when they are not listed in Ganclaw. Use trusted workspaces and account configuration. Antigravity follows the Codex sandbox setting (workspace-write by default); read-only also selects plan mode. In `plan` or `read-only` mode (including `cross_review`), Ganclaw denies approval-gated tool calls such as `run_command` and omits configured MCP servers during `NoMCP` turns, so Antigravity code reviews rely on file reads and any diff included in the prompt. Attachments are available as files in the workspace rather than sent as native image content. Requests for other actions that require approval are denied in headless operation. Provider health is reported as unknown because Antigravity does not expose a live quota check through this adapter.

## Amazon Ergo provider

Ergo is opt-in and uses the Codex app-server as its agent runtime with Amazon Bedrock. Add `"ergo"` to `providers` where you want it in the fallback order; the default providers do not change. Set `AWS_BEARER_TOKEN_BEDROCK` in the ganclaw service environment to a Bedrock API key authorized for Ergo. Invocations incur AWS charges. See [AWS's Ergo setup and IAM requirements](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-ergo-1-0-coding-tools.html).

```toml
providers = ["codex", "claude", "ergo"]

[ergo]
region = "us-west-2"
model = "us.amazon.ergo-1.0" # or "global.amazon.ergo-1.0"
```

The shown region and US-only cross-region profile are defaults. A global profile may route requests outside the US. Ergo uses `[codex]`'s binary and sandbox but has its own sessions under `<state_dir>/ergo-codex`. Its built-in web search is disabled because Bedrock does not support that server-side tool; configured MCP servers remain available. Ergo is text-only, so image requests skip it and use the next provider; an explicitly pinned Ergo image request fails instead. The Bedrock key is passed in the service and app-server environments. Codex excludes it from ordinary shell command environments, but other local processes running as the same user may still access it; use trusted processes and MCP servers. Existing providers retain their normal environment. Provider health is unknown. To prefer Ergo for drive conversations, set `provider = "ergo"` under `[app.drive]`; the chain falls back on errors classified as provider unavailability.

## Creating an agent

An agent is a workspace directory plus two config entries. ganclaw has no
command that creates one; everything below is files and a restart, so a person
or an AI assistant with shell access can do it. Only two things need a human:
creating the bot token with [@BotFather](https://t.me/BotFather), and logging
the `codex` / `claude` CLIs in.

**1. Create the workspace from the templates.** [`templates/workspace/`](templates/workspace/)
has a starter version of each default instruction file. Under the shipped
systemd unit, agents can only write inside `/home/ganclaw` (`ReadWritePaths`),
so put workspaces there:

```sh
sudo install -d -o ganclaw -g ganclaw /home/ganclaw/agents/support
sudo cp -r templates/workspace/. /home/ganclaw/agents/support/
sudo chown -R ganclaw:ganclaw /home/ganclaw/agents/support
```

Running ganclaw by hand, any directory your user can write works:
`cp -r templates/workspace/. ~/agents/support/`.

**2. Edit the files.** At minimum, fill in `IDENTITY.md` and replace the
purpose in `AGENTS.md`. When a message arrives, ganclaw reads the files named
in `instruction_files` from the workspace, in order, and sends them as the
system prompt, each under a `# FILE.md` heading. Missing or empty files are
skipped. ganclaw then appends a description of its own tools (`send_message`,
`ask_agent`, …), any `[[mcp_servers]]` that have a `description`, remote `[[machines]]`, and how to
send files, so the files don't need to explain those. The files are read again
for each message, so edits apply without a restart.

**3. Give the bot's token to ganclaw.** Create the bot with @BotFather and
put its token in the environment, under a name of your choosing. With the
systemd unit that is `/etc/ganclaw/ganclaw.env` (mode 600, owned by root):

```
GANCLAW_TELEGRAM_SUPPORT_TOKEN=...
```

**4. Add the agent and its bot to the config.** The names must be unique, and
the bot's `agent` must name an existing `[[agents]]` entry:

```toml
[[agents]]
name = "support"
workspace = "/home/ganclaw/agents/support"
# Optional per-agent overrides: codex_model, claude_model, sandbox, permission_mode.

[[telegram]]
name = "support"
agent = "support"
token_env = "GANCLAW_TELEGRAM_SUPPORT_TOKEN"
allow_users = [123456789]       # Telegram user IDs; required, open bots are refused
```

If you don't know your Telegram user ID, start with a placeholder ID, message
the bot, and read your real ID from the log line where ganclaw ignores you.
Config is read at startup and unknown keys are rejected, so a typo fails
immediately with the key's name.

**5. Restart and check.**

```sh
sudo systemctl restart ganclaw            # or restart `ganclaw serve`
ganclaw health -config /etc/ganclaw/ganclaw.toml    # provider logins and limits
ganclaw run --agent support "Introduce yourself and say what your job is"
```

`ganclaw run` goes through the running gateway, so it also proves the agent is
loaded; `GET /v1/agents` lists agents and bots too. Then message the bot.

To change an agent, edit its workspace files (no restart) or its config
entries (restart). To remove one, delete its `[[agents]]` and `[[telegram]]`
entries and restart; ganclaw leaves the workspace directory in place.

## Configuration

See [`ganclaw.example.toml`](ganclaw.example.toml) for every option. The main
sections:

| Section | Purpose |
|---|---|
| top level | `state_dir`, provider order, turn timeout, attachment retention, API socket |
| `[codex]`, `[claude]` | binaries, state directories, default model, sandbox / permission mode, web search |
| `[[agents]]` | name, workspace, instruction files, and optional per-agent `codex_model`, `sandbox`, `claude_model`, `permission_mode`, `antigravity_model`, `antigravity_mode`, and Drive Mode overrides (`drive_provider`, `drive_codex_model`, `drive_claude_model`, `drive_antigravity_model`) |
| `[[telegram]]` | bot name, agent, `token_env` (the environment variable holding its token), `allow_users` |
| `[[contacts]]` | names for people, so scripts say `--to alex` instead of chat IDs |
| `[[mcp_servers]]` | MCP servers given to every agent, with an optional `description` added to agents' instructions |
| `[transcribe]` | whisper.cpp voice transcription (off unless configured) |
| `[tts]` | optional server-side neural TTS for native app clients (e.g. ElevenLabs; off unless configured) |
| `[monitor]` | who to alert, stale-bot threshold, reminder interval, HTTP probes |
| `[openclaw_compat]` | fallback to the real OpenClaw CLI, default agent and notify contact for system events |

Secrets never go in the config file: each bot names the environment variable
that holds its token.

## CLI

```
ganclaw serve   -config ganclaw.toml          run the gateway
ganclaw health  -config ganclaw.toml          check provider logins and limits directly
ganclaw check   -config ganclaw.toml          check a running gateway and alert (for a timer)
sudo ganclaw update-clis                      update the codex and claude CLIs (see below)

ganclaw send --to alex "Disk is 90% full"                     plain message, no AI
ganclaw run  --agent support "Summarise today's tickets"      run an agent, print its reply
ganclaw run  --agent support --to alex --prompt-file task.md  run and deliver the reply to a chat
ganclaw status                                                provider availability

ganclaw app pair --name "Kyle's iPhone"       one-time code that pairs a phone with the app channel
ganclaw app devices                           list paired phones
ganclaw app unpair <id>                       revoke a phone
```

`--to app:<agent>` delivers to that agent's thread in the iOS app; with
`--session NAME` the run is listed there as a scheduled job.

A script that already has its report can list it as a job run without
running an agent: `ganclaw send --to app:<agent> --job NAME [--failed] -`
(text from stdin). Use the same NAME as `--session` would, so both kinds of
run group under one job. Add `--failed` when the report is a failure, or the
app shows the run as "No issues". To keep a Telegram copy, send that
separately as before.

For Dagu, the optional [reporting adapter](deploy/dagu/README.md) keeps actual
notifications visible in bot conversations while recording routine completion
receipts separately in Jobs.

Client commands find the gateway through `-socket`, `$GANCLAW_SOCKET`, or the
`api_socket` in the config. Exit codes are meant for schedulers:

| Code | Meaning | Retry? |
|---|---|---|
| 0 | ok | — |
| 2 | usage error | no |
| 3 | every provider is unavailable | later |
| 4 | unknown contact, bot or agent, or a bad request | no |
| 5 | timed out | maybe |
| 6 | busy (queue full, or the same idempotency key is running) | soon |
| 7 | gateway not reachable | later |

`run` options: `--session NAME` continues a named conversation (runs without
`--to` are otherwise one-off), `--timeout 10m`, `--idempotency-key KEY`,
`--json`.

## Local API

HTTP + JSON on a Unix socket (default `<state_dir>/ganclaw.sock`). The socket
is `0600` in a `0700` directory, and connections from users other than the
service user and root are refused (checked with `SO_PEERCRED`).

| Endpoint | Purpose |
|---|---|
| `POST /v1/send` | `{to, via?, text, idempotency_key?}` |
| `POST /v1/run` | `{agent, prompt, to?, via?, session?, timeout_seconds?, quiet?, heartbeat?, async?, source?, provider?, read_only?, label?, idempotency_key?}` |
| `GET /v1/tasks/{id}` | persisted background task status |
| `GET /v1/tasks?agent=support` | latest 50 tasks, optional agent filter |
| `GET /v1/messages?agent=support&limit=1` | recent app conversation messages (oldest first; default 1, max 50), optional agent filter |
| `POST /v1/followups` | `{agent, to, via?, session?, prompt, delay_seconds, quiet?, idempotency_key?}` → schedule a one-shot delayed checkback |
| `GET /v1/followups?agent=support&all=true` | list pending follow-ups (or recent history when `all=true`) |
| `DELETE /v1/followups/{id}` | cancel a pending follow-up |
| `GET /v1/status` | provider availability and limits |
| `GET /v1/agents` | agents, their bots, and contacts |
| `GET /v1/health` | providers, bot polling state and probe results |
| `POST /v1/app/pair` | `{name}` → a one-time pairing code for the app channel |
| `GET /v1/app/devices`, `DELETE /v1/app/devices/{id}` | list or unpair phones |

Errors are `{"ok": false, "error": {"code", "message"}}` with stable codes
(`unknown_contact`, `unavailable`, `busy`, …).

Asynchronous runs (including MCP `hand_off`) return `task_id` alongside the
existing `queued` and `target` fields. MCP `task_status` accepts `task_id`, or
an optional `agent` filter when discovering recent tasks. MCP `last_message`
reads recent finalized app conversation messages (default 1, max 50, optionally
filtered by `agent`; Telegram history is not stored locally). These local tools
share the socket's trust boundary; they are not isolated per agent.

Task records contain an ID, agent, state, timestamps and a fixed activity
label. They contain no prompts, answers, command arguments or reasoning.
`queued` means waiting for the router; `running` means the router dequeued
the task, including setup and provider waits. Codex item events and Claude
text/tool block starts update activity labels when available. `updated_at`
is the time of the latest observation, not a heartbeat or proof of continued
activity. There is no percentage estimate or guarantee of responsiveness.
`completed` means the turn and configured reply delivery returned without
error (quiet replies may intentionally be suppressed); `failed` covers setup,
provider and delivery errors. Failure details remain in the existing delivery
path rather than being copied into status.

Status is persisted in SQLite; the work queue is not. At gateway startup,
unfinished records become `failed` with an explicit outcome-unknown message.
Work is not resumed or retried automatically, since it may have had side
effects. Historical records are retained; discovery returns only the latest
50, while older IDs remain queryable. Older handoffs made before this feature
have no task records. Status persistence failures are logged; a stale record
must not be interpreted as proof that work is still active.

## App channel

The iOS app talks to ganclaw over HTTPS (`[app] listen`), separate from the
local socket. Every route under `/app/v1/` except `/pair` and `/health` needs
a device token from pairing (stored hashed). Plain HTTP is accepted only on
loopback, for use behind a TLS reverse proxy. Messages, files sent either
way and paired devices live in the SQLite database and `<state_dir>/app-files`.
See [apps/ios/README.md](apps/ios/README.md).

Optional server-side neural TTS (`[tts]`) adds `POST /app/v1/tts` (returning
`audio/mpeg` bytes) and advertises `capabilities.tts` on `GET /app/v1/me`.
Configure `provider = "elevenlabs"`, `api_key_env` (read from the environment
and stripped from agent subprocesses), and `voice_id`. `model` defaults to
`eleven_flash_v2_5` for low latency and 0.5x credit usage on ElevenLabs' free
tier; `eleven_v3*` and `eleven_v4*` models (such as `eleven_v4_turbo`)
automatically stream over ElevenLabs' Text to Dialogue WebSocket. When `[tts]`
is omitted, TTS is disabled and native clients use on-device
speech with no extra requests; when enabled, clients automatically fall back
silently to on-device speech if offline, timed out, or out of quota.

### Drive Mode model and provider overrides

You can configure a faster, lower-cost provider or model for conversational
Drive Mode turns (and `fast: true` delegated runs) while keeping higher-tier
models for regular background work (`hand_off`, `ask_agent`, scheduled jobs,
follow-ups) and regular chat:

```toml
[app.drive]
provider = "claude"            # optional; preferred first with fallback to remaining providers
claude_model = "haiku"
codex_model = "gpt-5.4-mini"
antigravity_model = ""
```

Any `[[agents]]` entry can override the `[app.drive]` defaults with
`drive_provider`, `drive_claude_model`, `drive_codex_model`, and
`drive_antigravity_model`. Overrides apply to conversational Drive Mode turns
(`drive_mode` or `voice` requests on `/app/v1/threads/{agent}/messages`) and to
delegated runs that explicitly pass `fast: true` (`hand_off`, `ask_agent`, or
`POST /v1/run`); regular background workers without `fast: true` keep the
agent's normal provider and model settings. If `provider`
or `drive_provider` is configured, it must be listed in `providers`; ganclaw
tries it first and falls back to the remaining configured providers if it is
unavailable or cooling down. Because each provider keeps its own session
history, pointing `provider` or `drive_provider` at a different provider than
regular chat means Drive Mode and typed chat will maintain separate
conversation memory; the same applies to delegated runs (`hand_off`/`ask_agent`)
that reuse a named `session` (or share a chat) if you switch `fast` on and off
between turns, so keep `fast` consistent within a named session or start a fresh
session. If you want shared history across both modes, override only the model
on your primary provider instead. When overriding a model on the
same provider used for regular chat, also set the normal
`[codex]`/`[claude]`/`[antigravity]` `model` (or per-agent `*_model`) so
regular turns switch back explicitly after a Drive Mode turn (especially after
a provider restart).

## Browser and other MCP servers

Add stdio MCP servers under `[[mcp_servers]]`; ganclaw passes them to Codex
(as `-c mcp_servers.*` settings) and Claude (a generated `--mcp-config` whose
tools are pre-allowed). A headless browser with
[Playwright MCP](https://github.com/microsoft/playwright-mcp):

```toml
[[mcp_servers]]
name = "browser"
command = "node"
args = ["/path/to/@playwright/mcp/cli.js", "--headless", "--isolated"]
description = "Headless browser, logged out. Use for public pages."
```

To let agents use a browser that is logged in to your accounts, from your own
network, see [`deploy/macos/`](deploy/macos/): it runs a separate Chrome
profile on a Mac and reaches it over a restricted SSH reverse tunnel, which
can also give agents SSH access to the Mac.

## Running as a service

[`deploy/`](deploy/) has hardened systemd units:

- `ganclaw.service` runs the gateway as a dedicated user, reading secrets from
  a root-only `EnvironmentFile`. ganclaw strips its own `GANCLAW_*` variables
  before starting providers, so agents never see bot tokens.
- `ganclaw-check.service` + `.timer` run `ganclaw check` every 5 minutes as
  root, and when the gateway fails. Alerts go through the gateway, or straight
  to Telegram if the gateway is down: once when a problem starts, a reminder
  every few hours, and once when it clears.

## Updating the CLIs

New models and defaults arrive with new versions of the `codex` and `claude`
CLIs; ganclaw itself has no model list. Keep the CLIs as root-owned files
the service user can't write (so agents can't replace them), and update them
by hand:

```sh
ganclaw update-clis -check          # show installed and available versions
sudo ganclaw update-clis            # update both
sudo ganclaw update-clis -channel latest
```

Each download is checked against its published SHA-256 and must report the
expected version before it replaces the old binary, which is kept as
`<bin>.prev`. A new `claude` is used from the next turn. A new `codex` needs
a gateway restart, which happens once no turn is running (`-wait`, default
`turn_timeout` + 10m); if the gateway doesn't come back, both binaries are restored.

## Security model

Agents can run commands, so the real boundary is the operating system:

- Run ganclaw as a dedicated, unprivileged user. Agents can do what that user
  can do.
- The systemd unit makes the system read-only, limits writes to the service
  user's home, blocks privilege escalation and caps memory and CPU.
- Codex's sandbox and Claude's permission modes add limits inside that; the
  defaults are cautious (`workspace-write`, `acceptEdits`). Loosen them per
  agent if you'd rather rely on the user account alone, and keep them strict
  for agents that read untrusted content such as email — that is where prompt
  injection comes from.
- Bots only answer users in `allow_users`, in private chats.
- Phones need a device token from `ganclaw app pair` (shell access on the
  server); tokens are stored as SHA-256 hashes and can be revoked with
  `ganclaw app unpair`.
- Anything in `[[mcp_servers]]` command lines appears in the process list:
  keep secrets out of it.

## Migrating from OpenClaw

`ganclaw openclaw-compat` (or the binary invoked as `openclaw`, e.g. through a
symlink) accepts OpenClaw's `message send`, `agent` and `system event`
commands and their JSON output. Bots and agents ganclaw doesn't know yet are
handed to the real OpenClaw CLI (`[openclaw_compat] fallback_bin`), so you can
point every script at ganclaw first and move bots over one at a time: copy a
bot's token, add its `[[agents]]` and `[[telegram]]` entries, remove it from
OpenClaw, restart both.

## Development

```sh
go test -race ./...
git config core.hooksPath .githooks   # optional: scan commits for secrets with gitleaks
```

Tests don't call real services: providers run against in-memory fakes, and
the store uses a temporary SQLite database. `internal/transcribe` has an
integration test that runs real `ffmpeg` and `whisper-cli` when
`GANCLAW_TEST_WHISPER_BIN`, `GANCLAW_TEST_WHISPER_MODEL` and
`GANCLAW_TEST_AUDIO` are set.

The Codex app-server protocol schema is vendored in
`internal/provider/codex/schema` (regenerate with
`codex app-server generate-json-schema --out <dir>`).

## Roadmap

- Slack
- Webhook endpoints that start agent runs (with signature checks)
- Push notifications for the iOS app (APNs) and an Android app
- Group chats

## License

[MIT](LICENSE)

The native app's **Tasks** inbox filter is separate from agent conversations
and scheduled jobs. It reads the same persisted worker task IDs and lifecycle
states as `task_status`: queued/running tasks are active; completed/failed tasks
move automatically to **Archived tasks**. Progress is the latest fixed activity
observation, not a heartbeat or a percentage. The view polls every three seconds
while open and shows observation age. Both lists support loading older pages.

When the app channel is enabled, new asynchronous runs mirror final replies and
files into read-only `task:<task_id>` app message threads. These threads emit no
ordinary inbox events, are excluded from inbox previews, and cannot be opened
through agent thread routes. Worker execution without an explicit session gets
an isolated conversation. Explicit session names still reuse their named worker
conversation. Worker session names are no longer treated as scheduled job names;
an explicit job label remains supported. Original result delivery (including to
`app:<agent>`) and local status-query APIs/MCP tools remain intact. The delivered
result intentionally remains visible in the requesting conversation.

Authenticated app routes are `GET /app/v1/runs` (currently queued and running
turns across all channels and background work, also pushed live as `runs` events
over `/app/v1/events` for the **Running** tab and Mac sidebar), `GET /app/v1/tasks`
(active by default; `archived=true` for terminal history) and
`GET /app/v1/tasks/{id}/messages`.
Task lists page by `before=<cursor>` with 100 records per page; message history
pages by `before=<message_id>`. These share the app's existing paired-device
trust boundary, with no per-device task ownership restriction.

No automatic retention or purge is implemented. Archive means retained history,
not deletion; task result files are copied into app storage. Old tasks created
before task history capture have lifecycle metadata but no retroactive result
messages, and runs made while the app channel is disabled do not capture app
history. Quiet replies can be retained in task history even when delivery is
suppressed. History capture failures mark the task failed via the existing
reply/file failure lifecycle, even if original delivery succeeded. Worker replies
are delivered as final messages rather than streamed while task capture is on;
this keeps background typing and intermediate worker content out of the inbox.

Native iOS push setup and signing requirements: [notifications](apps/ios/docs/notifications.md).

### Remote machines

Configure `[[machines]]` to make a remote computer discoverable to every
agent under both providers. Each entry has a unique `name`, optional
`description` and `capabilities`, and SSH access, a `browser_server`, or both.
`browser_server` references an existing `[[mcp_servers]]` entry; it does not
register another browser server.

The optional `[machines.ssh]` table accepts `host`, `port`, `user`, and
`identity_file`. Only `host` is required for SSH; omitted options use the
SSH client's settings, including aliases in its config. Use an absolute
path for `identity_file`. Ganclaw supplies a shell-quoted SSH command prefix
with batch mode, strict host verification, and a connection timeout. Set up
the trusted host key and authentication beforehand.

Machine entries provide instructions, not new tools or permission grants.
Agents need a terminal tool with network access to run SSH. They are told to
report offline machines instead of repeatedly retrying. Config is loaded at
startup, so restart Ganclaw after changing machine entries. See the example
config for a Mac development machine. Keep private key contents, passwords,
and tokens out of machine fields: all agents receive these instructions.
