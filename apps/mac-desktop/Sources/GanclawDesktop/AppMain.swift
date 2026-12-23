import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import GanclawDesktopCore

struct LaunchOptions {
    var port: UInt16 = 9444
    var token: String?
    var insecureNoAuth: Bool = false
    var allowSensitive: Bool = false
    var showMenuBar: Bool = true
    var enableHotkey: Bool = true
    var checkPermissionsOnly: Bool = false
    var runnerURL: URL = RunnerConfig.defaultEndpoint
    var runnerModel: String = RunnerConfig.defaultModel
    var liveModel: String = GeminiLiveProtocol.defaultModel
    var runnerBackend: String = "auto" // auto | codex | http
    var codexBin: String?
    var codexModel: String?
    var runnerAPIKey: String?
    var runnerConfigured: Bool = false

    static func parse(args: [String], env: [String: String]) throws -> LaunchOptions {
        var opts = LaunchOptions()
        var tokenFilePath: String?
        var runnerKeyFilePath: String?
        var explicitRunnerURL: String?
        if let rawPort = env["GANCLAW_DESKTOP_PORT"], let p = UInt16(rawPort) {
            opts.port = p
        }
        if env["GANCLAW_DESKTOP_ALLOW_SENSITIVE"] == "1" {
            opts.allowSensitive = true
        }
        if let tf = env["GANCLAW_DESKTOP_TOKEN_FILE"], !tf.isEmpty {
            tokenFilePath = tf
        } else if let envTok = env["GANCLAW_DESKTOP_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envTok.isEmpty {
            opts.token = envTok
        }
        if let ru = env["GANCLAW_RUNNER_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ru.isEmpty {
            explicitRunnerURL = ru
        }
        if let rm = env["GANCLAW_RUNNER_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rm.isEmpty {
            opts.runnerModel = rm
        }
        if let lm = env["GANCLAW_LIVE_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !lm.isEmpty {
            opts.liveModel = lm
        }
        if let rb = env["GANCLAW_RUNNER_BACKEND"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rb.isEmpty {
            opts.runnerBackend = rb
        }
        if let cb = env["GANCLAW_CODEX_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !cb.isEmpty {
            opts.codexBin = cb
        }
        if let cm = env["GANCLAW_CODEX_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !cm.isEmpty {
            opts.codexModel = cm
        }
        if let kf = env["GANCLAW_RUNNER_KEY_FILE"], !kf.isEmpty {
            runnerKeyFilePath = kf
        } else if let envKey = env["GANCLAW_RUNNER_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envKey.isEmpty {
            opts.runnerAPIKey = envKey
        }

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--port":
                guard i + 1 < args.count, let p = UInt16(args[i + 1]) else {
                    throw DesktopError.badRequest("--port requires a valid port number (1-65535)")
                }
                opts.port = p
                i += 1
            case "--token-file":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--token-file requires a path")
                }
                tokenFilePath = args[i + 1]
                opts.token = nil
                i += 1
            case "--runner-url":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--runner-url requires an http(s) URL")
                }
                explicitRunnerURL = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                i += 1
            case "--runner-model":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--runner-model requires a model name")
                }
                let m = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !m.isEmpty else {
                    throw DesktopError.badRequest("--runner-model must not be empty")
                }
                opts.runnerModel = m
                i += 1
            case "--live-model":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--live-model requires a model name")
                }
                let m = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !m.isEmpty else {
                    throw DesktopError.badRequest("--live-model must not be empty")
                }
                opts.liveModel = m
                i += 1
            case "--runner-backend":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--runner-backend requires auto, codex, or http")
                }
                opts.runnerBackend = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                i += 1
            case "--codex-bin":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--codex-bin requires a path")
                }
                opts.codexBin = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                i += 1
            case "--codex-model":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--codex-model requires a model name")
                }
                let m = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !m.isEmpty else {
                    throw DesktopError.badRequest("--codex-model must not be empty")
                }
                opts.codexModel = m
                i += 1
            case "--runner-key-file":
                guard i + 1 < args.count else {
                    throw DesktopError.badRequest("--runner-key-file requires a path")
                }
                runnerKeyFilePath = args[i + 1]
                opts.runnerAPIKey = nil
                i += 1
            case "--insecure-no-auth":
                opts.insecureNoAuth = true
            case "--allow-sensitive":
                opts.allowSensitive = true
            case "--no-menu-bar":
                opts.showMenuBar = false
            case "--no-hotkey":
                opts.enableHotkey = false
            case "--check-permissions":
                opts.checkPermissionsOnly = true
            default:
                break
            }
            i += 1
        }

        if opts.checkPermissionsOnly {
            return opts
        }

        var isLocalRunnerURL = false
        if let rawURL = explicitRunnerURL {
            guard let validated = TaskRunnerCore.validateEndpointURL(rawURL) else {
                throw DesktopError.badRequest(
                    "invalid --runner-url '\(rawURL)': must use https:// (plain http:// is allowed only for loopback 127.0.0.1/localhost/::1)"
                )
            }
            opts.runnerURL = validated.url
            isLocalRunnerURL = validated.isLoopback
        }

        guard ["auto", "codex", "http"].contains(opts.runnerBackend) else {
            throw DesktopError.badRequest("invalid --runner-backend '\(opts.runnerBackend)': want auto, codex, or http")
        }

        if let keyPath = runnerKeyFilePath {
            let raw: String
            do {
                raw = try String(contentsOfFile: keyPath, encoding: .utf8)
            } catch {
                throw DesktopError.badRequest("failed to read runner key file '\(keyPath)': \(error.localizedDescription)")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DesktopError.badRequest("runner key file '\(keyPath)' is empty")
            }
            opts.runnerAPIKey = trimmed
        }

        opts.runnerConfigured = (opts.runnerAPIKey != nil) || isLocalRunnerURL

        if let path = tokenFilePath {
            let raw: String
            do {
                raw = try String(contentsOfFile: path, encoding: .utf8)
            } catch {
                throw DesktopError.badRequest("failed to read token file '\(path)': \(error.localizedDescription)")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DesktopError.badRequest("token file '\(path)' is empty")
            }
            opts.token = trimmed
        }

        if opts.token == nil && !opts.insecureNoAuth {
            throw DesktopError.badRequest(
                "bearer token is required (pass --token-file <path>, GANCLAW_DESKTOP_TOKEN_FILE, or explicit --insecure-no-auth)"
            )
        }
        return opts
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let options: LaunchOptions
    private let pauseFlag = PauseFlag()
    private var controller: DesktopController!
    private var taskRunner: (any DesktopTaskExecuting)?
    private var server: LoopbackHTTPServer!
    private var quickBar: QuickBarController?
    private var hotkey: GlobalHotkey?
    private var isLiveActive: Bool = false
    private var statusItem: NSStatusItem?
    private var statusLineItem: NSMenuItem?
    private var pauseItem: NSMenuItem?
    private var axItem: NSMenuItem?
    private var srItem: NSMenuItem?

    init(options: LaunchOptions) {
        self.options = options
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = DesktopController(pauseFlag: pauseFlag, allowSensitive: options.allowSensitive) { [weak self] paused in
            Task { @MainActor in
                if paused {
                    self?.quickBar?.stopAllForPauseOrShutdown()
                    if let runner = self?.taskRunner {
                        Task { await runner.abortForPause() }
                    }
                }
                self?.updateIcon(paused: paused)
            }
        }

        let resolvedCodexPath = CodexBinaryLocator.locate(explicitPath: options.codexBin)
        let runner: (any DesktopTaskExecuting)?
        let backendLabel: String
        switch options.runnerBackend {
        case "codex":
            if let path = resolvedCodexPath {
                runner = CodexRunner(
                    codexPath: path,
                    preferredModel: options.codexModel,
                    controller: controller,
                    pauseFlag: pauseFlag
                )
                backendLabel = "ChatGPT (Codex)"
                fputs("ganclaw-desktop: using local Codex backend at \(path)\n", stderr)
            } else {
                runner = nil
                backendLabel = "Codex not found"
                fputs("ganclaw-desktop: --runner-backend codex requested but codex binary not found\n", stderr)
            }
        case "http":
            if options.runnerConfigured {
                let cfg = RunnerConfig(
                    endpointURL: options.runnerURL,
                    model: options.runnerModel,
                    apiKey: options.runnerAPIKey
                )
                runner = TaskRunner(config: cfg, controller: controller, pauseFlag: pauseFlag)
                backendLabel = options.runnerModel
            } else {
                runner = nil
                backendLabel = ""
            }
        default: // "auto": prefer HTTP if explicitly configured (key or loopback URL), else auto-use local ChatGPT Codex!
            if options.runnerConfigured {
                let cfg = RunnerConfig(
                    endpointURL: options.runnerURL,
                    model: options.runnerModel,
                    apiKey: options.runnerAPIKey
                )
                runner = TaskRunner(config: cfg, controller: controller, pauseFlag: pauseFlag)
                backendLabel = options.runnerModel
            } else if let path = resolvedCodexPath {
                runner = CodexRunner(
                    codexPath: path,
                    preferredModel: options.codexModel,
                    controller: controller,
                    pauseFlag: pauseFlag
                )
                backendLabel = "ChatGPT (Codex)"
                fputs("ganclaw-desktop: auto-enabled local Codex backend at \(path)\n", stderr)
            } else {
                runner = nil
                backendLabel = ""
            }
        }
        self.taskRunner = runner

        server = LoopbackHTTPServer(port: options.port, token: options.token, controller: controller, taskRunner: runner)
        do {
            try server.start()
        } catch {
            fputs("ganclaw-desktop: failed to start HTTP server: \(error.localizedDescription)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        if options.showMenuBar {
            // Only pass the API key to Gemini Live when the configured endpoint is Google's host
            // (or default), so a non-Google key (e.g. OpenAI/OpenRouter) isn't sent to Google.
            let host = options.runnerURL.host?.lowercased() ?? ""
            let isGoogleEndpoint = host == "googleapis.com" || host.hasSuffix(".googleapis.com")
            let liveKey = isGoogleEndpoint ? options.runnerAPIKey : nil
            let bar = QuickBarController(
                controller: controller,
                taskRunner: runner,
                pauseFlag: pauseFlag,
                geminiAPIKey: liveKey,
                liveModel: options.liveModel,
                backendLabel: backendLabel
            ) { [weak self] live in
                guard let self else { return }
                self.isLiveActive = live
                self.updateIcon(paused: self.pauseFlag.isPaused())
            }
            self.quickBar = bar
            if options.enableHotkey {
                let hk = GlobalHotkey()
                hk.registerOptionSpace { [weak self] in
                    self?.quickBar?.toggle()
                }
                self.hotkey = hk
            }
            setupMenuBar()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey?.unregister()
        quickBar?.stopAllForPauseOrShutdown()
        taskRunner?.terminateSync()
        server?.stop()
        controller?.shutdown()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateIcon(paused: false)

        let menu = NSMenu()
        menu.delegate = self

        let header = NSMenuItem(title: "Ganclaw Desktop (127.0.0.1:\(options.port))", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        statusLineItem = header

        let openBar = NSMenuItem(title: "Show Command Bar (⌥Space)", action: #selector(toggleCommandBar), keyEquivalent: "")
        openBar.target = self
        menu.addItem(openBar)

        let pause = NSMenuItem(title: "Pause Desktop Control", action: #selector(togglePause), keyEquivalent: "p")
        pause.target = self
        menu.addItem(pause)
        pauseItem = pause

        menu.addItem(.separator())

        let ax = NSMenuItem(title: "Accessibility: Checking…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        ax.target = self
        menu.addItem(ax)
        axItem = ax

        let sr = NSMenuItem(title: "Screen Recording: Checking…", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        sr.target = self
        menu.addItem(sr)
        srItem = sr

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Ganclaw Desktop", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        refreshMenuState(paused: false)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState(paused: pauseFlag.isPaused())
    }

    private func updateIcon(paused: Bool) {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        let desc: String
        if paused {
            symbolName = "pause.circle"
            desc = "Ganclaw Desktop (Paused)"
        } else if isLiveActive {
            symbolName = "waveform.circle.fill"
            desc = "Ganclaw Desktop (Live)"
        } else {
            symbolName = "desktopcomputer"
            desc = "Ganclaw Desktop (Active)"
        }
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)
        button.image?.isTemplate = !isLiveActive
    }

    private func refreshMenuState(paused: Bool) {
        let axOK = AXIsProcessTrusted()
        let srOK = CGPreflightScreenCaptureAccess()
        statusLineItem?.title = paused
            ? "Paused (127.0.0.1:\(options.port))"
            : "Active on 127.0.0.1:\(options.port)"
        pauseItem?.title = paused ? "Resume Desktop Control" : "Pause Desktop Control"
        axItem?.title = axOK ? "Accessibility: Granted" : "Accessibility: Missing (Open Settings…)"
        srItem?.title = srOK ? "Screen Recording: Granted" : "Screen Recording: Missing (Open Settings…)"
        updateIcon(paused: paused)
    }

    @objc private func toggleCommandBar() {
        quickBar?.toggle()
    }

    @objc private func togglePause() {
        let paused = controller.togglePaused()
        refreshMenuState(paused: paused)
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

@main
struct GanclawDesktopMain {
    static func main() {
        // Ignore SIGPIPE so writing to a dead child pipe returns EPIPE instead of terminating the app.
        signal(SIGPIPE, SIG_IGN)
        let opts: LaunchOptions
        do {
            opts = try LaunchOptions.parse(args: CommandLine.arguments, env: ProcessInfo.processInfo.environment)
        } catch {
            fputs("ganclaw-desktop: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
        if opts.checkPermissionsOnly {
            let ax = AXIsProcessTrusted()
            let sr = CGPreflightScreenCaptureAccess()
            print("accessibility=\(ax) screen_recording=\(sr)")
            exit((ax && sr) ? 0 : 1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate(options: opts)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
