package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/kyleparisi/ganclaw/internal/agent"
	"github.com/kyleparisi/ganclaw/internal/api"
	"github.com/kyleparisi/ganclaw/internal/apns"
	"github.com/kyleparisi/ganclaw/internal/appchannel"
	"github.com/kyleparisi/ganclaw/internal/attachments"
	"github.com/kyleparisi/ganclaw/internal/config"
	"github.com/kyleparisi/ganclaw/internal/followup"
	"github.com/kyleparisi/ganclaw/internal/gateway"
	"github.com/kyleparisi/ganclaw/internal/openitems"
	"github.com/kyleparisi/ganclaw/internal/procexec"
	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/provider/antigravity"
	"github.com/kyleparisi/ganclaw/internal/provider/claude"
	"github.com/kyleparisi/ganclaw/internal/provider/codex"
	"github.com/kyleparisi/ganclaw/internal/router"
	"github.com/kyleparisi/ganclaw/internal/store"
	"github.com/kyleparisi/ganclaw/internal/telegram"
	"github.com/kyleparisi/ganclaw/internal/transcribe"
	"github.com/kyleparisi/ganclaw/internal/tts"
)

// cmdServe starts every configured bot and the API, and serves until
// interrupted.
func cmdServe(ctx context.Context, args []string) (result error) {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	path := fs.String("config", "ganclaw.toml", "config file")
	fs.Parse(args)

	cfg, err := config.Load(*path)
	if err != nil {
		return err
	}
	log, err := newLogger(os.Stderr, cfg.LogLevel)
	if err != nil {
		return err
	}
	if len(cfg.Telegram) == 0 && !cfg.App.Enabled() {
		return errors.New("no channels configured: add a [[telegram]] bot or [app] listen")
	}

	// Resolve every token before starting anything.
	tokens := map[string]string{}
	for _, t := range cfg.Telegram {
		tok, err := t.Token(os.Getenv)
		if err != nil {
			return err
		}
		tokens[t.Name] = tok
	}
	var ttsClient *tts.Client
	if cfg.TTS.Enabled() {
		key, err := cfg.TTS.APIKey(os.Getenv)
		if err != nil {
			return err
		}
		ttsClient, err = tts.New(tts.Config{
			Provider:     cfg.TTS.Provider,
			APIKey:       key,
			VoiceID:      cfg.TTS.VoiceID,
			Model:        cfg.TTS.Model,
			OutputFormat: cfg.TTS.OutputFormat,
			Timeout:      cfg.TTS.Timeout.Duration,
		})
		if err != nil {
			return err
		}
	}

	st, err := store.Open(filepath.Join(cfg.StateDir, "ganclaw.db"))
	if err != nil {
		return err
	}
	defer st.Close()

	ctx, cancel := context.WithCancel(ctx)
	var wg sync.WaitGroup
	errc := make(chan error, len(cfg.Telegram)+2)
	var closeChain func()
	defer func() {
		cancel()
		wg.Wait()
		if closeChain != nil {
			closeChain()
		}
		close(errc)
		result = errors.Join(append([]error{result}, collect(errc)...)...)
	}()

	// Bind the app channel before starting providers, which can take
	// minutes; it answers 503 "starting" until everything is up.
	var appHandler appStartup
	if cfg.App.Enabled() {
		ln, err := listenApp(cfg.App)
		if err != nil {
			return err
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := serveApp(ctx, cfg.App, ln, &appHandler, log); err != nil {
				errc <- err
				cancel()
			}
		}()
	}

	chain, closeProviders, err := buildChain(ctx, cfg, log)
	if err != nil {
		return err
	}
	closeChain = closeProviders

	appendix := mediaAppendix
	if tools := toolsAppendix(cfg); tools != "" {
		appendix = tools + "\n\n" + mediaAppendix
	}
	if machines := machinesAppendix(cfg); machines != "" {
		appendix += "\n\n" + machines
	}
	reportsByParent := map[string][]string{}
	for _, a := range cfg.Agents {
		if a.Parent != "" {
			reportsByParent[a.Parent] = append(reportsByParent[a.Parent], a.Name)
		}
	}
	agents := map[string]agent.Agent{}
	for _, a := range cfg.Agents {
		if fi, err := os.Stat(a.Workspace); err != nil || !fi.IsDir() {
			return fmt.Errorf("agent %q: workspace %s is not a directory", a.Name, a.Workspace)
		}
		agentAppendix := appendix
		if coo := cooAppendix(a.Name, reportsByParent[a.Name]); coo != "" {
			if agentAppendix != "" {
				agentAppendix += "\n\n"
			}
			agentAppendix += coo
		}
		agents[a.Name] = buildAgent(a, cfg.App.Drive, agentAppendix)
	}

	var transcriber func(context.Context, string) (string, error)
	if tc := cfg.Transcribe; tc.WhisperBin != "" {
		transcriber = transcribe.New(transcribe.Config{
			Whisper:  tc.WhisperBin,
			Model:    tc.Model,
			Language: tc.Language,
			FFmpeg:   tc.FFmpegBin,
			Threads:  tc.Threads,
			Logger:   log,
		}).Transcribe
		log.Info("voice transcription enabled", "model", filepath.Base(tc.Model))
	}

	loc := cfg.Location()
	r := router.New(ctx, router.Config{
		Agents:      agents,
		Store:       st,
		Run:         chain.Run,
		Warm:        chain.Warm,
		Status:      chain.Status,
		Transcribe:  transcriber,
		TurnTimeout: cfg.TurnTimeout.Duration,
		Timezone:    strings.TrimSpace(cfg.Timezone),
		Logger:      log,
	})

	wg.Add(1)
	go func() {
		defer wg.Done()
		housekeeping(ctx, log, st, agents, cfg.AttachmentRetention.Duration)
	}()

	bots := map[string]*telegram.Bot{}
	botNames := make([]string, 0, len(cfg.Telegram))
	for _, t := range cfg.Telegram {
		bot := &telegram.Bot{
			Name:       t.Name,
			Agent:      t.Agent,
			Client:     &telegram.Client{Token: tokens[t.Name]},
			AllowUsers: t.AllowUsers,
			Store:      st,
			Submit:     r.Submit,
			Commands:   router.Commands,
			Logger:     log,
		}
		bots[t.Name] = bot
		botNames = append(botNames, t.Name)
	}
	for _, bot := range bots {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := bot.Run(ctx); err != nil {
				errc <- err
				cancel()
			}
		}()
	}

	var app *appchannel.Channel
	if cfg.App.Enabled() {
		app = &appchannel.Channel{
			Agents:     agents,
			Store:      st,
			Submit:     r.Submit,
			Warm:       r.Warm,
			ActiveRuns: r.ActiveRuns,
			FilesDir:   filepath.Join(cfg.StateDir, "app-files"),
			Logger:     log,
		}
		r.SetOnRunsChanged(app.PublishRuns)
		sender, err := apns.New(cfg.App.APNs)
		if err != nil {
			return err
		}
		if sender != nil {
			app.Push = sender.Send
		}
		if ttsClient != nil {
			app.TTSStream = ttsClient.SynthesizeStream
			log.Info("server TTS enabled", "provider", cfg.TTS.Provider, "model", cfg.TTS.Model)
		}
		if cfg.App.Realtime.Enabled {
			var codexP *codex.Provider
			for _, p := range chain.Providers {
				if cp, ok := p.(*codex.Provider); ok {
					codexP = cp
					break
				}
			}
			if codexP != nil {
				app.Realtime = &appchannel.RealtimeBackend{
					Start:        codexP.StartRealtime,
					Stop:         codexP.StopRealtime,
					DefaultVoice: cfg.App.Realtime.Voice,
				}
				log.Info("app realtime voice enabled", "voice", cfg.App.Realtime.Voice)
			} else {
				log.Warn("app.realtime.enabled is true but codex provider is not configured; realtime disabled")
			}
		}
		if err := app.Start(ctx); err != nil {
			return err
		}
	}

	if err := st.InterruptTasks(ctx); err != nil {
		return err
	}

	gw := &gateway.Gateway{Ctx: ctx, Router: r, Store: st, Agents: agents, Bots: bots, App: app, HasProvider: chain.Has, Logger: log}
	if app != nil {
		app.TeamPulse = gw.TeamPulse
		app.OnParentReply = gw.NotifyParentOfReportReply
	}
	resolver := api.Resolver{Contacts: cfg.Contacts, Bots: botNames}.Resolve
	reminderTarget := func(agentName string) string {
		if _, ok := agents[agentName]; !ok {
			return ""
		}
		if app != nil {
			return "app:" + agentName
		}
		if len(cfg.Contacts) == 1 {
			if target, err := resolver(cfg.Contacts[0].Name, gw.AgentBot(agentName)); err == nil {
				return target.String()
			}
		}
		return ""
	}
	sched := followup.New(followup.Config{
		Store:          st,
		Validate:       gw.CheckFollowupTarget,
		RunTurn:        gw.RunFollowup,
		Notify:         gw.NotifyFollowup,
		Location:       loc,
		OpenItemTarget: reminderTarget,
		Logger:         log,
	})
	if err := sched.Interrupt(ctx); err != nil {
		return err
	}
	openItemHooks := openitems.Hooks{
		OnSave: func(hctx context.Context, item store.OpenItem) {
			if err := sched.SyncOpenItem(hctx, item, reminderTarget(item.Agent)); err != nil {
				log.Warn("sync open item reminder", "open_item", item.ID, "agent", item.Agent, "err", err)
			}
		},
		OnDelete: func(hctx context.Context, id string) {
			if err := sched.CancelOpenItem(hctx, id); err != nil {
				log.Warn("cancel open item reminder", "open_item", id, "err", err)
			}
		},
	}
	if app != nil {
		app.OpenItemHooks = openItemHooks
	}
	if err := sched.SyncAllOpenItems(ctx, reminderTarget); err != nil {
		log.Warn("initial open item reminder sync failed", "err", err)
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		sched.Run(ctx)
	}()
	apiSrv := &api.Server{
		Resolve:  resolver,
		Send:     gw.Send,
		SendJob:  gw.SendJob,
		Run:      gw.Run,
		Status:   chain.Status,
		AgentBot: gw.AgentBot,
		Agents:   gw.ListAgents(contactNames(cfg.Contacts)),
		Health:   gw.Health(version, chain.Status, monitorProbes(cfg), nil),
		ScheduleFollowup: func(ctx context.Context, req api.FollowupRequest, target api.Target) (store.Followup, error) {
			f := store.Followup{
				Agent:   req.Agent,
				To:      target.String(),
				Session: req.Session,
				Prompt:  req.Prompt,
				Quiet:   req.Quiet == nil || *req.Quiet,
			}
			if req.At != "" {
				dueAt, err := time.Parse(time.RFC3339Nano, req.At)
				if err != nil {
					dueAt, err = followup.ParseAt(req.At, time.Now(), loc)
					if err != nil {
						return store.Followup{}, err
					}
				}
				return sched.ScheduleAt(ctx, f, dueAt)
			}
			delay, err := followup.ValidateDelaySeconds(req.DelaySeconds)
			if err != nil {
				return store.Followup{}, err
			}
			return sched.Schedule(ctx, f, delay)
		},
		Followups:        st.ListFollowups,
		CancelFollowup:   st.CancelFollowup,
		TeamStatus:       gw.TeamStatus,
		SendToReport:     gw.SendToReport,
		MarkReportRead:   gw.MarkReportRead,
		SetReportIgnored: gw.SetReportIgnored,
		Store:            st,
		OpenItemHooks:    openItemHooks,
		Location:         loc,
		Logger:           log,
	}
	if app != nil {
		apiSrv.Pair = func(_ context.Context, name string) (api.PairResponse, error) {
			code, exp := app.NewPairCode(name)
			return pairResponse(cfg.App.PublicURL, code, exp), nil
		}
		apiSrv.Devices = func(ctx context.Context) ([]api.DeviceInfo, error) {
			ds, err := st.AppDevices(ctx)
			out := make([]api.DeviceInfo, len(ds))
			for i, d := range ds {
				out[i] = api.DeviceInfo{ID: d.ID, Name: d.Name, Created: d.Created, LastSeen: d.LastSeen}
			}
			return out, err
		}
		apiSrv.Unpair = func(ctx context.Context, id string) error {
			ok, err := st.RemoveAppDevice(ctx, id)
			if err == nil && !ok {
				return api.Errorf(api.CodeBadRequest, "no paired device %q", id)
			}
			return err
		}
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		if err := apiSrv.Serve(ctx, cfg.APISocket); err != nil {
			errc <- err
			cancel()
		}
	}()

	if app != nil {
		appHandler.Ready(app.Handler(version))
	}
	log.Info("ganclaw running", "version", version, "bots", len(cfg.Telegram), "app", cfg.App.Enabled(), "agents", len(agents), "providers", cfg.Providers)
	<-ctx.Done()
	log.Info("shutting down")
	wg.Wait()
	r.Wait()
	return nil
}

func collect(errc <-chan error) []error {
	var errs []error
	for err := range errc {
		errs = append(errs, err)
	}
	return errs
}

// buildChain constructs providers in the configured fallback order. The
// returned func closes them.
func buildChain(ctx context.Context, cfg *config.Config, log *slog.Logger) (*provider.Chain, func(), error) {
	chain := &provider.Chain{Logger: log}
	servers, err := mcpServers(cfg)
	if err != nil {
		return nil, nil, err
	}
	var claudeMCP string
	if len(servers) > 0 {
		claudeMCP = filepath.Join(cfg.StateDir, "claude-mcp.json")
		if err := os.MkdirAll(cfg.StateDir, 0o700); err != nil {
			return nil, nil, err
		}
		if err := writeClaudeMCPConfig(claudeMCP, servers); err != nil {
			return nil, nil, err
		}
		names := make([]string, len(servers))
		for i, m := range servers {
			names[i] = m.Name
		}
		log.Info("mcp servers for agents", "servers", names)
	}
	// Providers (and every shell command their agents run) inherit this
	// environment: never pass ganclaw's own secrets, and give each
	// provider only its own credentials.
	isSecretVar := func(k string) bool { return isGanclawSecretVar(cfg, k) }
	codexEnv := func() []string {
		return procexec.FilterEnv(os.Environ(), func(k string) bool {
			return isSecretVar(k) || k == "CLAUDE_CODE_OAUTH_TOKEN"
		})
	}
	claudeEnv := func() []string { return procexec.FilterEnv(os.Environ(), isSecretVar) }
	closeAll := func() {
		for _, p := range chain.Providers {
			p.Close()
		}
	}
	for _, name := range cfg.Providers {
		switch name {
		case "ergo":
			token, ok := os.LookupEnv("AWS_BEARER_TOKEN_BEDROCK")
			if !ok || token == "" {
				closeAll()
				return nil, nil, errors.New("ergo: AWS_BEARER_TOKEN_BEDROCK is required")
			}
			home := filepath.Join(cfg.StateDir, "ergo-codex")
			if err := os.MkdirAll(home, 0o700); err != nil {
				closeAll()
				return nil, nil, fmt.Errorf("ergo: create session directory: %w", err)
			}
			overrides := ergoOverrides(cfg, servers)
			p, err := codex.New(ctx, codex.Config{
				Bin: cfg.Codex.Bin, CodexHome: home, Model: cfg.Ergo.Model,
				Sandbox: cfg.Codex.Sandbox, Overrides: overrides, ClientVersion: version, Logger: log,
				Environ: func() []string {
					env := procexec.FilterEnv(os.Environ(), func(k string) bool {
						return isSecretVar(k) || k == "CLAUDE_CODE_OAUTH_TOKEN" || k == "AWS_BEARER_TOKEN_BEDROCK" || k == "AWS_REGION" || k == "AWS_DEFAULT_REGION"
					})
					return append(env, "AWS_BEARER_TOKEN_BEDROCK="+token, "AWS_REGION="+cfg.Ergo.Region)
				},
			})
			if err != nil {
				closeAll()
				return nil, nil, fmt.Errorf("ergo: %w", err)
			}
			chain.Providers = append(chain.Providers, &ergoProvider{backend: p})
		case "codex":
			p, err := codex.New(ctx, codex.Config{
				Bin:                   cfg.Codex.Bin,
				CodexHome:             cfg.Codex.Home,
				Model:                 cfg.Codex.Model,
				Sandbox:               cfg.Codex.Sandbox,
				Overrides:             codexOverrides(cfg, servers),
				ClientVersion:         version,
				Environ:               codexEnv,
				Logger:                log,
				EnableExperimentalAPI: cfg.App.Enabled() && cfg.App.Realtime.Enabled,
			})
			if err != nil {
				closeAll()
				return nil, nil, err
			}
			chain.Providers = append(chain.Providers, p)
		case "antigravity":
			mcp := make([]antigravity.MCPServer, 0, len(servers))
			for _, server := range servers {
				mcp = append(mcp, antigravity.MCPServer{Name: server.Name, Command: server.Command, Args: server.Args, Env: server.Env})
			}
			chain.Providers = append(chain.Providers, antigravity.New(antigravity.Config{
				Bin: cfg.Antigravity.Bin, Model: cfg.Antigravity.Model, Mode: cfg.Antigravity.Mode, Sandbox: cfg.Codex.Sandbox, MCPServers: mcp,
				Environ: func() []string {
					return procexec.FilterEnv(os.Environ(), func(k string) bool {
						return isSecretVar(k) || k == "CLAUDE_CODE_OAUTH_TOKEN" || k == "ANTHROPIC_API_KEY" || k == "ANTHROPIC_AUTH_TOKEN" || k == "OPENAI_API_KEY" || k == "CODEX_HOME"
					})
				},
			}))
		case "claude":
			chain.Providers = append(chain.Providers, claude.New(claude.Config{
				Bin:            cfg.Claude.Bin,
				ConfigDir:      cfg.Claude.ConfigDir,
				Model:          cfg.Claude.Model,
				PermissionMode: cfg.Claude.PermissionMode,
				ExtraArgs:      cfg.Claude.ExtraArgs,
				MCPConfig:      claudeMCP,
				AllowedTools:   claudeAllowedTools(cfg, servers),
				Environ:        claudeEnv,
				Logger:         log,
			}))
		}
	}
	return chain, closeAll, nil
}

func buildAgent(a config.Agent, drive config.DriveMode, appendix string) agent.Agent {
	return agent.Agent{
		Name:             a.Name,
		Workspace:        a.Workspace,
		Parent:           a.Parent,
		InstructionFiles: a.InstructionFiles,
		Appendix:         appendix,
		Settings: provider.Settings{
			CodexModel:       a.CodexModel,
			CodexSandbox:     a.Sandbox,
			AntigravityModel: a.AntigravityModel,
			AntigravityMode:  a.AntigravityMode,
			ClaudeModel:      a.ClaudeModel,
			PermissionMode:   a.PermissionMode,
		},
		Drive: agentDriveSettings(drive, a),
	}
}

func agentDriveSettings(global config.DriveMode, a config.Agent) agent.DriveSettings {
	return agent.DriveSettings{
		Provider: firstNonEmpty(a.DriveProvider, global.Provider),
		Settings: provider.Settings{
			CodexModel:       firstNonEmpty(a.DriveCodexModel, global.CodexModel),
			ClaudeModel:      firstNonEmpty(a.DriveClaudeModel, global.ClaudeModel),
			AntigravityModel: firstNonEmpty(a.DriveAntigravityModel, global.AntigravityModel),
		},
	}
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

func isGanclawVar(k string) bool { return strings.HasPrefix(k, "GANCLAW_") }

func isGanclawSecretVar(cfg *config.Config, k string) bool {
	if isGanclawVar(k) {
		return true
	}
	if cfg != nil && cfg.TTS.APIKeyEnv != "" && k == cfg.TTS.APIKeyEnv {
		return true
	}
	return false
}

// cmdHealth prints each provider's login/limit status and exits non-zero
// if no provider is available.
func cmdHealth(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("health", flag.ExitOnError)
	path := fs.String("config", "ganclaw.toml", "config file")
	fs.Parse(args)

	cfg, err := config.Load(*path)
	if err != nil {
		return err
	}
	log, err := newLogger(os.Stderr, "warn")
	if err != nil {
		return err
	}
	chain, closeChain, err := buildChain(ctx, cfg, log)
	if err != nil {
		return err
	}
	defer closeChain()

	statuses := chain.Status(ctx)
	fmt.Println(provider.FormatStatus(statuses, time.Now()))
	for _, s := range statuses {
		if s.Available || !s.Known {
			return nil
		}
	}
	return errors.New("no provider is available")
}

// housekeeping deletes old attachments and idempotency keys at startup
// and then daily.
func housekeeping(ctx context.Context, log *slog.Logger, st *store.Store, agents map[string]agent.Agent, retention time.Duration) {
	t := time.NewTicker(24 * time.Hour)
	defer t.Stop()
	for {
		if n, err := st.PruneIdempotency(ctx, 7*24*time.Hour); err != nil {
			log.Warn("prune idempotency keys", "err", err)
		} else if n > 0 {
			log.Info("old idempotency keys removed", "count", n)
		}
		if n, err := st.PruneFollowups(ctx, 7*24*time.Hour); err != nil {
			log.Warn("prune follow-ups", "err", err)
		} else if n > 0 {
			log.Info("old follow-ups removed", "count", n)
		}
		for _, a := range agents {
			n, err := attachments.Sweep(attachments.Dir(a.Workspace), retention, time.Now())
			if err != nil {
				log.Warn("sweep attachments", "agent", a.Name, "err", err)
			} else if n > 0 {
				log.Info("old attachments removed", "agent", a.Name, "count", n)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}
