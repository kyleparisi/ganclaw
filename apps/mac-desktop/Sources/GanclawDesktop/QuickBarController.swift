import AppKit
import Foundation
import GanclawDesktopCore
import SwiftUI

private final class QuickBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class QuickBarModel: ObservableObject {
    @Published var inputText: String = ""
    @Published var isRunningCommand: Bool = false
    @Published var isLocalListening: Bool = false
    @Published var liveState: LiveSessionUpdate.State = .idle
    @Published var micLevel: Float = 0
    @Published var statusLine: String = "⌥Space · Local commands, Vision OCR & Gemini Live"
    @Published var latencyBadge: String = ""
    @Published var transcriptLine: String = ""
    @Published var isError: Bool = false
    @Published var focusTrigger: Int = 0

    var isLiveActive: Bool {
        switch liveState {
        case .connecting, .live: return true
        default: return false
        }
    }
}

/// Manages the native floating macOS command bar (Option+Space), local on-device voice
/// recognition, Tier 0 instant execution, Tier 2 fast REST tasks, and Tier 3 Gemini Live.
@MainActor
final class QuickBarController: NSObject, NSWindowDelegate {
    private let controller: DesktopController
    private let taskRunner: (any DesktopTaskExecuting)?
    private let pauseFlag: PauseFlag
    private let geminiAPIKey: String?
    private let liveModel: String
    private let backendLabel: String
    private let onLiveStateChanged: ((Bool) -> Void)?

    private let model = QuickBarModel()
    private let localVoice = LocalVoiceRecognizer()
    private var liveSession: GeminiLiveSession?
    private var activeLiveID: UUID?
    private var panel: QuickBarPanel?
    private var previousApp: NSRunningApplication?

    init(
        controller: DesktopController,
        taskRunner: (any DesktopTaskExecuting)?,
        pauseFlag: PauseFlag,
        geminiAPIKey: String?,
        liveModel: String,
        backendLabel: String = "Local",
        onLiveStateChanged: ((Bool) -> Void)? = nil
    ) {
        self.controller = controller
        self.taskRunner = taskRunner
        self.pauseFlag = pauseFlag
        self.geminiAPIKey = geminiAPIKey
        self.liveModel = liveModel
        self.backendLabel = backendLabel
        self.onLiveStateChanged = onLiveStateChanged
        super.init()
        self.model.statusLine = backendLabel.isEmpty
            ? "⌥Space · Tier 0 local commands & Vision OCR"
            : "⌥Space · Tier 0 OCR + \(backendLabel)"
    }

    func toggle() {
        if let p = panel, p.isVisible {
            if liveSession != nil {
                // Capture whichever app the user switched to while Live was running, then focus bar.
                capturePreviousApp()
                p.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                model.focusTrigger &+= 1
            } else {
                hide()
            }
        } else {
            show()
        }
    }

    func show() {
        capturePreviousApp()
        let p = ensurePanel()
        positionPanel(p)
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.focusTrigger &+= 1
    }

    func hide() {
        // Closing or dismissing the command bar also stops Live mic/screen streaming
        // so streaming can never continue invisibly in the background.
        stopAllForPauseOrShutdown()
        panel?.orderOut(nil)
        if let prev = previousApp, !prev.isTerminated {
            prev.activate(options: [])
        }
    }

    func stopAllForPauseOrShutdown() {
        localVoice.stop(commit: false)
        model.isLocalListening = false
        let live = liveSession
        liveSession = nil
        activeLiveID = nil
        if let live {
            Task { await live.stop() }
        }
        model.liveState = .idle
        model.micLevel = 0
        model.latencyBadge = ""
        onLiveStateChanged?(false)
    }

    private func capturePreviousApp() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
    }

    private func restorePreviousAppIfNeeded() async {
        guard let prev = previousApp, !prev.isTerminated else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != prev.processIdentifier {
            _ = prev.activate(options: [])
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func submitTextCommand(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.isError = false

        // If Gemini Live is open, send directly over the open WebSocket with a fresh screen frame.
        if let live = liveSession {
            if model.liveState != .live {
                model.statusLine = "Still connecting to Gemini Live… try again in a moment"
                return
            }
            model.inputText = ""
            Task {
                await restorePreviousAppIfNeeded()
                let sent = await live.sendTypedCommand(text)
                if !sent {
                    self.model.statusLine = "Live session was not ready to send"
                }
            }
            return
        }

        model.inputText = ""

        guard !model.isRunningCommand else { return }
        model.isRunningCommand = true
        model.statusLine = "Running…"
        model.latencyBadge = ""

        let prevAppName = previousApp?.localizedName

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.model.isRunningCommand = false }

            // Return focus to the target app before issuing clicks/scrolls/keys.
            self.panel?.orderOut(nil)
            await self.restorePreviousAppIfNeeded()

            let t0 = Date()
            do {
                // Tier 0: zero-LLM local command parser + Apple Vision ANE OCR (~15-110 ms)
                if let fast = try await self.controller.tryFastLocalCommand(text, targetApp: prevAppName) {
                    let ms = max(1, Int((Date().timeIntervalSince(t0) * 1000.0).rounded()))
                    self.model.statusLine = fast.summary
                    self.model.latencyBadge = "\(ms) ms · \(fast.tier)"
                    self.model.isError = false
                    self.showQuietStatus()
                    return
                }

                // Tier 2: fast runner (local ChatGPT Codex subscription or HTTP endpoint).
                // Do not lock `app` to prevAppName here: QuickBar is user-initiated and should
                // allow cross-app commands like "open Mail and check unread messages" (the
                // previous app was already restored above for the initial screenshot).
                guard let runner = self.taskRunner else {
                    self.model.statusLine = "Install ChatGPT/Codex or add runner.key for open-ended tasks (scroll/open/click/type work offline)"
                    self.model.isError = true
                    self.showQuietStatus()
                    return
                }

                let res = try await runner.runWithProgress(TaskRequestDTO(goal: text)) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.model.isRunningCommand else { return }
                        self.model.statusLine = progress
                    }
                }
                self.model.statusLine = res.summary
                self.model.latencyBadge = "\(res.totalMS) ms · \(res.model)"
                self.model.isError = !res.done
                self.showQuietStatus()
            } catch {
                self.model.statusLine = error.localizedDescription
                self.model.isError = true
                self.showQuietStatus()
            }
        }
    }

    private func toggleLocalVoice() {
        if model.isLiveActive {
            toggleLiveMode()
        }
        if localVoice.isListening {
            localVoice.stop(commit: true)
            model.isLocalListening = false
            return
        }
        model.isError = false
        model.statusLine = "Listening on-device (Apple Speech)…"
        model.latencyBadge = "local"
        model.isLocalListening = true

        localVoice.start(
            onPartial: { [weak self] partial in
                self?.model.inputText = partial
            },
            onFinal: { [weak self] finalText in
                guard let self else { return }
                self.model.isLocalListening = false
                self.submitTextCommand(finalText)
            },
            onError: { [weak self] errMsg in
                guard let self else { return }
                self.model.isLocalListening = false
                self.model.statusLine = errMsg
                self.model.isError = true
            }
        )
    }

    private func toggleLiveMode() {
        // Gate on `liveSession != nil` (not async `isLiveActive`) so rapid double-clicks
        // during the permission/connect await can never spawn a second untracked session.
        if let existing = liveSession {
            liveSession = nil
            activeLiveID = nil
            Task { await existing.stop() }
            model.liveState = .idle
            model.micLevel = 0
            model.statusLine = "Live stopped"
            model.latencyBadge = ""
            onLiveStateChanged?(false)
            return
        }

        localVoice.stop(commit: false)
        model.isLocalListening = false

        guard let key = geminiAPIKey, !key.isEmpty else {
            model.statusLine = "Put a Google AI Studio key in runner.key to enable Gemini Live"
            model.isError = true
            return
        }

        model.isError = false
        model.transcriptLine = ""
        model.liveState = .connecting
        model.statusLine = "Connecting to \(liveModel)…"
        model.latencyBadge = "…"

        let live = GeminiLiveSession(
            apiKey: key,
            model: liveModel,
            controller: controller,
            pauseFlag: pauseFlag
        ) { [weak self] update in
            Task { @MainActor [weak self] in
                self?.applyLiveUpdate(update)
            }
        }
        self.liveSession = live
        self.activeLiveID = live.sessionID
        onLiveStateChanged?(true)
        Task { [weak self] in
            await self?.restorePreviousAppIfNeeded()
            await live.start()
        }
    }

    private func applyLiveUpdate(_ u: LiveSessionUpdate) {
        // Ignore stale callbacks from any previously stopped session.
        guard u.sessionID == activeLiveID else { return }

        model.liveState = u.state
        if let lvl = u.micLevel {
            model.micLevel = lvl
        }
        if let note = u.statusNote {
            model.statusLine = note
        }
        if let ut = u.userTranscript {
            model.transcriptLine = "You: \(ut)"
        }
        if let at = u.assistantTranscript, !at.isEmpty {
            model.transcriptLine = at
        }
        switch u.state {
        case .live:
            model.isError = false
            model.latencyBadge = "LIVE"
        case .connecting:
            model.isError = false
            model.latencyBadge = "…"
        case .error(let msg):
            model.statusLine = msg
            model.isError = true
            model.micLevel = 0
            model.latencyBadge = ""
            liveSession = nil
            activeLiveID = nil
            onLiveStateChanged?(false)
        case .idle:
            model.micLevel = 0
            model.latencyBadge = ""
            liveSession = nil
            activeLiveID = nil
            onLiveStateChanged?(false)
        }
    }

    private func showQuietStatus() {
        let p = ensurePanel()
        positionPanel(p)
        p.orderFront(nil)
    }

    private func ensurePanel() -> QuickBarPanel {
        if let existing = panel {
            return existing
        }
        let view = QuickBarView(
            model: model,
            onSubmit: { [weak self] text in self?.submitTextCommand(text) },
            onToggleMic: { [weak self] in self?.toggleLocalVoice() },
            onToggleLive: { [weak self] in self?.toggleLiveMode() },
            onDismiss: { [weak self] in self?.hide() }
        )
        let hosting = NSHostingView(rootView: view)
        let p = QuickBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 96),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Exclude the floating bar from ScreenCaptureKit frames so it never blocks or
        // pollutes screenshots sent to Vision OCR or Gemini Live.
        p.sharingType = .none
        p.contentView = hosting
        p.delegate = self
        self.panel = p
        return p
    }

    private func positionPanel(_ p: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let width: CGFloat = 600
        let height: CGFloat = 96
        let x = visible.midX - width / 2
        let y = visible.minY + 48
        p.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = 18
        v.layer?.masksToBounds = true
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct QuickBarView: View {
    @ObservedObject var model: QuickBarModel
    let onSubmit: (String) -> Void
    let onToggleMic: () -> Void
    let onToggleLive: () -> Void
    let onDismiss: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: model.isLiveActive ? "waveform.circle.fill" : "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(model.isLiveActive ? Color.red : Color.accentColor)

                TextField("Command your Mac… (e.g. scroll down, click Reply, open Chrome)", text: $model.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .focused($isFocused)
                    .onSubmit {
                        onSubmit(model.inputText)
                    }

                if model.isRunningCommand {
                    ProgressView()
                        .controlSize(.small)
                }

                Button(action: onToggleMic) {
                    Image(systemName: model.isLocalListening ? "mic.fill" : "mic")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.isLocalListening ? Color.white : Color.primary)
                        .frame(width: 28, height: 28)
                        .background(model.isLocalListening ? Color.blue : Color.primary.opacity(0.1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Local voice command (on-device Apple Speech)")

                Button(action: onToggleLive) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.isLiveActive ? Color.white : Color.red)
                            .frame(width: 7, height: 7)
                            .scaleEffect(model.isLiveActive ? (1.0 + CGFloat(model.micLevel) * 0.5) : 1.0)
                        Text(model.isLiveActive ? "Stop" : "Live")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(model.isLiveActive ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(model.isLiveActive ? Color.red : Color.primary.opacity(0.1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Gemini Live voice + live screen sharing")

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                Text(model.transcriptLine.isEmpty ? model.statusLine : model.transcriptLine)
                    .font(.system(size: 11))
                    .foregroundStyle(model.isError ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if !model.latencyBadge.isEmpty {
                    Text(model.latencyBadge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.isLiveActive ? Color.red : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(VisualEffectBackground())
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(model.isLiveActive ? Color.red.opacity(0.55) : Color.primary.opacity(0.14), lineWidth: 1)
        )
        .padding(4)
        .onChange(of: model.focusTrigger) { _, _ in
            isFocused = true
        }
        .onAppear {
            isFocused = true
        }
    }
}
