package main

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/kyleparisi/ganclaw/internal/config"
)

// tomlString quotes s as a TOML basic string.
func tomlString(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range s {
		switch {
		case r == '"':
			b.WriteString(`\"`)
		case r == '\\':
			b.WriteString(`\\`)
		case r == '\n':
			b.WriteString(`\n`)
		case r == '\t':
			b.WriteString(`\t`)
		case r < 0x20 || r == 0x7f:
			fmt.Fprintf(&b, `\u%04X`, r)
		default:
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String()
}

func tomlStrings(ss []string) string {
	q := make([]string, len(ss))
	for i, s := range ss {
		q[i] = tomlString(s)
	}
	return "[" + strings.Join(q, ", ") + "]"
}

// codexOverrides turns config into codex `-c key=value` settings.
func codexOverrides(cfg *config.Config, servers []config.MCPServer) []string {
	out := []string{"web_search=" + tomlString(cfg.Codex.WebSearch)}
	for _, m := range servers {
		p := "mcp_servers." + m.Name + "."
		out = append(out, p+"command="+tomlString(m.Command))
		if len(m.Args) > 0 {
			out = append(out, p+"args="+tomlStrings(m.Args))
		}
		if len(m.Env) > 0 {
			keys := make([]string, 0, len(m.Env))
			for k := range m.Env {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			kv := make([]string, len(keys))
			for i, k := range keys {
				kv[i] = tomlString(k) + " = " + tomlString(m.Env[k])
			}
			out = append(out, p+"env={"+strings.Join(kv, ", ")+"}")
		}
		if m.ToolTimeoutSec > 0 {
			out = append(out, fmt.Sprintf("%stool_timeout_sec=%d", p, m.ToolTimeoutSec))
		}
	}
	return out
}

// writeClaudeMCPConfig writes the servers in claude's --mcp-config format.
func writeClaudeMCPConfig(path string, servers []config.MCPServer) error {
	type server struct {
		Command string            `json:"command"`
		Args    []string          `json:"args,omitempty"`
		Env     map[string]string `json:"env,omitempty"`
	}
	doc := struct {
		MCPServers map[string]server `json:"mcpServers"`
	}{MCPServers: map[string]server{}}
	for _, m := range servers {
		doc.MCPServers[m.Name] = server{Command: m.Command, Args: m.Args, Env: m.Env}
	}
	data, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(data, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// claudeAllowedTools is the configured list plus every MCP server's tools.
func claudeAllowedTools(cfg *config.Config, servers []config.MCPServer) []string {
	tools := append([]string(nil), cfg.Claude.AllowedTools...)
	for _, m := range servers {
		tools = append(tools, "mcp__"+m.Name)
	}
	return tools
}

// mcpServers is the configured servers plus ganclaw's own agent tools.
func mcpServers(cfg *config.Config) ([]config.MCPServer, error) {
	servers := append([]config.MCPServer(nil), cfg.MCPServers...)
	if cfg.DisableAgentTools {
		return servers, nil
	}
	for _, m := range servers {
		if m.Name == "ganclaw" {
			return nil, fmt.Errorf("mcp server name %q is reserved for ganclaw's agent tools (set disable_agent_tools to use it)", m.Name)
		}
	}
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	// ToolTimeoutSec is forwarded to Codex's MCP client (Claude and Antigravity
	// use their own client timeouts) so long ask_agent/cross_review calls don't
	// time out at Codex's 60s default.
	timeoutSec := int(cfg.TurnTimeout.Duration.Seconds())
	if timeoutSec <= 0 {
		timeoutSec = 2100
	}
	return append(servers, config.MCPServer{
		Name:           "ganclaw",
		Command:        exe,
		Args:           []string{"mcp"},
		Env:            map[string]string{"GANCLAW_SOCKET": cfg.APISocket},
		ToolTimeoutSec: timeoutSec,
	}), nil
}

func contactNames(cs []config.Contact) []string {
	out := make([]string, len(cs))
	for i, c := range cs {
		out[i] = c.Name
	}
	return out
}

// toolsAppendix describes the MCP servers that have descriptions, for
// agents' instructions. Empty if none do.
func toolsAppendix(cfg *config.Config) string {
	var lines []string
	for _, m := range cfg.MCPServers {
		if m.Description != "" {
			lines = append(lines, fmt.Sprintf("- %s: %s", m.Name, m.Description))
		}
	}
	if !cfg.DisableAgentTools {
		desc := "message a person (send_message), ask another agent and get its answer (ask_agent), run a read-only cross-model code review on a pinned provider (cross_review), hand a task to another agent whose reply goes to a person (hand_off), list agents and contacts (list_agents), read recent app messages (last_message), and schedule/list/cancel delayed follow-up checkbacks (schedule_followup, list_followups, cancel_followup)."
		if hasManagedReports(cfg) {
			desc = "message a person (send_message), ask another agent and get its answer (ask_agent), run a read-only cross-model code review on a pinned provider (cross_review), hand a task to another agent whose reply goes to a person (hand_off), list agents and contacts (list_agents), read recent app messages (last_message), schedule/list/cancel delayed follow-up checkbacks (schedule_followup, list_followups, cancel_followup), and manage direct reports (team_status, send_to_report, mark_report_read, set_report_ignored)."
		}
		lines = append(lines, "- ganclaw: "+desc)
	}
	if len(lines) == 0 {
		return ""
	}
	return "# Tool servers (provided by ganclaw)\n\n" + strings.Join(lines, "\n")
}

// mediaAppendix tells agents how to send files in chat replies; it follows
// toolsAppendix in every agent's instructions.
const mediaAppendix = "# Sending files\n\n" +
	"To send an image or file to the person you're chatting with, put `MEDIA: /absolute/path/to/file` on its own line in your reply, one line per file. " +
	"ganclaw uploads each file after your message and removes the line. Images are shown as photos; up to 50 MB per file. " +
	"Write your reply text as usual; Markdown is rendered."

func hasManagedReports(cfg *config.Config) bool {
	if cfg == nil {
		return false
	}
	for _, a := range cfg.Agents {
		if a.Parent != "" {
			return true
		}
	}
	return false
}

// cooAppendix describes a manager/COO agent's direct reports and conversational
// workflow. Empty when agentName has no configured direct reports.
func cooAppendix(agentName string, reports []string) string {
	if len(reports) == 0 {
		return ""
	}
	sorted := append([]string(nil), reports...)
	sort.Strings(sorted)
	return fmt.Sprintf(`# Managing your direct reports

You are %q, the conversational manager (COO) for these direct-report agents: %s.

Speak like a real human COO having a clear, linear conversation—especially in Drive Mode:
- Do not dump raw checklists or read every unread message at once. Summarize what actually needs the user's attention right now and walk through items one at a time.
- Each turn may start with a live [Team pulse: ...] line showing unread counts, pending approvals, active work, and ignored reports.
- Call team_status(parent=%q) for an instant, read-only view of unread messages (with exact IDs), active runs, pending approvals, and open items—do not call ask_agent just to check status.
- When the user gives a directive for a report, call send_to_report(agent=..., prompt=..., from=%q) to post directly into that report's main chat (pass reply_to when answering an approval prompt). Keep the conversation moving without blocking; when the report finishes, its reply will be routed back through you to relay in your own voice.
- Once you have briefed the user on a report's unread updates—or the user asks to skip or clear them—call mark_report_read(agent=..., through_message_id=...) with the exact highest message ID you covered so newer messages arriving mid-turn stay unread.
- If the user asks to ignore or pause a report for now (or bring one back), call set_report_ignored(agent=..., ignored=true|false). Do not bring up ignored reports unless the user explicitly asks about them.`, agentName, strings.Join(sorted, ", "), agentName, agentName)
}
