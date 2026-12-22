import AppKit
import SwiftUI

/// Native macOS Hands-Free Voice Mode sheet. Harmonizes with the warm light
/// Relay desktop theme instead of reusing the dark portrait iOS car HUD.
struct MacDriveView: View {
    @Environment(AppStore.self) private var store
    @State private var hoveringAgent = false
    @State private var hoveringShort = false
    @State private var hoveringTranscript = false
    @State private var hoveringClose = false
    @State private var agentMenuTrigger = 0

    private static let surfaceBg = Color(hex: 0xFAF9F6)

    var body: some View {
        let d = store.state.drive
        VStack(spacing: 0) {
            header(d)
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 8)

            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 14) {
                        MacWaveform(phase: d.phase, muted: d.muted, size: 104)

                        VStack(spacing: 5) {
                            Text(MacDriveCopy.phaseTitle(phase: d.phase, muted: d.muted, agent: d.agent, heardEmpty: d.heard.isEmpty))
                                .font(.system(size: 12.5, weight: .bold))
                                .tracking(1.4)
                                .foregroundStyle(d.muted && d.phase == .listening ? Theme.muted : Theme.amberText)
                                .control("drive.phase", label: MacDriveCopy.phaseTitle(phase: d.phase, muted: d.muted, agent: d.agent, heardEmpty: d.heard.isEmpty))
                            Text(MacDriveCopy.subtitle(phase: d.phase, muted: d.muted, liveRealtime: d.liveRealtime))
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.text2)
                                .multilineTextAlignment(.center)
                        }

                        if hasTranscriptContent(d) {
                            transcriptCard(d)
                                .padding(.top, 4)
                        }

                        if d.detailsSaved {
                            Text(MacDriveCopy.detailsSaved)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.muted)
                                .control("drive.detailsSaved")
                        }

                        if let err = d.error {
                            Text(err)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.red)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Theme.redSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .control("drive.error")
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            controls(d)
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 20)
        }
        .frame(width: 560, height: 530)
        .background(Self.surfaceBg)
        .preferredColorScheme(.light)
        .sheet(isPresented: Binding(get: { store.state.drive.transcriptPresented }, set: { store.send(.driveTranscript($0)) })) {
            MacDriveTranscriptView()
                .environment(store)
        }
    }

    // MARK: Header

    private func header(_ d: DriveState) -> some View {
        let otherUnread = store.state.driveOtherUnreadCount
        let otherUnreadBadge = AgentSummary.unreadBadgeText(otherUnread)
        return HStack(spacing: 10) {
            CButton("drive.agent") { agentMenuTrigger += 1 } label: {
                HStack(spacing: 8) {
                    AgentAvatar(name: d.agent ?? "?", size: 24)
                    Text(Theme.displayName(d.agent ?? "Pick an agent"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let badge = otherUnreadBadge {
                        Text(badge)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Theme.blue, in: Capsule())
                            .fixedSize()
                            .control("drive.agent.unread", label: badge)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                }
                .padding(.leading, 6)
                .padding(.trailing, 12)
                .frame(height: 34)
                .frame(maxWidth: 280, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .background(hoveringAgent ? Theme.chip : Theme.card, in: Capsule(style: .circular))
                .overlay(Capsule(style: .circular).strokeBorder(otherUnread > 0 ? Theme.blue.opacity(0.45) : Theme.line, lineWidth: 1))
                .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottomLeading) {
                MacPopUpMenuAnchor(
                    trigger: $agentMenuTrigger,
                    agents: store.state.driveSelectorAgents,
                    selected: d.agent,
                    onSelect: { store.selectDriveAgent($0) }
                )
                .frame(width: 1, height: 1)
                .opacity(0.001)
                .allowsHitTesting(false)
            }
            .onHover { hoveringAgent = $0 }
            .accessibilityLabel(MacDriveCopy.agentButtonLabel(agent: d.agent, otherUnread: otherUnread))

            Spacer()

            CButton("drive.short") { store.send(.driveShortAnswers(!d.shortAnswers)) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(d.shortAnswers ? "Short answers" : "Full answers")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(shortPillFill(active: d.shortAnswers), in: Capsule(style: .circular))
                .overlay(Capsule(style: .circular).strokeBorder(d.shortAnswers ? Theme.amber.opacity(0.35) : Theme.line, lineWidth: 1))
                .foregroundStyle(d.shortAnswers ? Theme.amberText : Theme.text2)
                .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
            .onHover { hoveringShort = $0 }
            .help("Toggle concise spoken replies")
            .accessibilityAddTraits(d.shortAnswers ? .isSelected : [])

            Button { store.exitDrive() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.text2)
                    .frame(width: 28, height: 28)
                    .background(hoveringClose ? Theme.segment : Theme.chip, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.line, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringClose = $0 }
            .help("End voice mode (Esc)")
            .accessibilityLabel("Close voice mode")
        }
    }

    private func shortPillFill(active: Bool) -> Color {
        if active {
            return hoveringShort ? Theme.amber.opacity(0.24) : Theme.amberChip
        }
        return hoveringShort ? Theme.segment : Theme.chip
    }

    // MARK: Transcript Card

    private func hasTranscriptContent(_ d: DriveState) -> Bool {
        if !d.heard.isEmpty || d.lastQuestion != nil || d.lastAnswer != nil { return true }
        if d.phase == .thinking, let agent = d.agent, streamedReply(agent) != nil { return true }
        return false
    }

    private func transcriptCard(_ d: DriveState) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if !d.heard.isEmpty {
                    Text(d.heard)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                        .control("drive.heard")
                } else {
                    if let q = d.lastQuestion {
                        Text("You: \(q)")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(2)
                            .control("drive.question")
                    }
                    if let a = d.lastAnswer {
                        Text(a)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .lineSpacing(2)
                            .lineLimit(3)
                            .control("drive.answer")
                    } else if d.phase == .thinking, let agent = d.agent, let s = streamedReply(agent) {
                        Text(s)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.text2)
                            .lineSpacing(2)
                            .lineLimit(3)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .animation(.easeOut(duration: 0.15), value: d.heard)

            Theme.lineSoft.frame(height: 1)

            CButton("drive.transcript") { store.send(.driveTranscript(true)) } label: {
                HStack(spacing: 4) {
                    Text("View full conversation")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                    Spacer()
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.blue)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(hoveringTranscript ? Theme.blueSoft.opacity(0.35) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringTranscript = $0 }
            .accessibilityLabel("View full conversation")
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.04), radius: 8, y: 2)
    }

    private func streamedReply(_ agent: String) -> String? {
        let t = store.state.thread(agent)
        guard let id = t.streaming.keys.max(), id > store.state.drive.askedAfter, let s = t.streaming[id], !s.isEmpty else { return nil }
        return s.components(separatedBy: "\n---").first
    }

    // MARK: Transport Controls

    private func controls(_ d: DriveState) -> some View {
        HStack(alignment: .top, spacing: 40) {
            if d.phase == .speaking {
                MacTransportButton(
                    id: "drive.stop",
                    icon: "stop.fill",
                    title: "Stop",
                    hint: nil,
                    accessibilityLabel: "Stop speaking",
                    enabled: true
                ) { store.stopDriveSpeaking() }
            } else {
                MacTransportButton(
                    id: "drive.repeat",
                    icon: "arrow.counterclockwise",
                    title: "Repeat",
                    hint: nil,
                    accessibilityLabel: "Repeat last answer",
                    enabled: !d.liveRealtime && d.lastAnswer != nil
                ) { store.repeatLastAnswer() }
            }

            MacPrimaryVoiceButton(muted: d.muted) {
                store.setDriveMuted(!d.muted)
            }

            MacTransportButton(
                id: "drive.exit",
                icon: "xmark",
                title: "End",
                hint: "Esc",
                accessibilityLabel: "End voice mode",
                enabled: true,
                cancelShortcut: true
            ) { store.exitDrive() }
        }
    }
}

private struct MacTransportButton: View {
    var id: String
    var icon: String
    var title: String
    var hint: String?
    var accessibilityLabel: String
    var enabled: Bool
    var cancelShortcut: Bool = false
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 6) {
            button
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.45)
                .onHover { hovering = $0 }
                .accessibilityLabel(accessibilityLabel)
                .padding(.top, 8)

            VStack(spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(enabled ? Theme.text2 : Theme.muted)
                if let hint {
                    Text(hint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.muted)
                }
            }
        }
        .frame(width: 68)
    }

    @ViewBuilder
    private var button: some View {
        let base = CButton(id, action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(enabled ? Theme.ink : Theme.muted)
                .frame(width: 44, height: 44)
                .background(hovering && enabled ? Theme.segment : Theme.chip, in: Circle())
                .overlay(Circle().strokeBorder(Theme.line, lineWidth: 1))
                .contentShape(Circle())
        }
        if cancelShortcut {
            base.keyboardShortcut(.cancelAction)
        } else {
            base
        }
    }
}

private struct MacPrimaryVoiceButton: View {
    var muted: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 6) {
            CButton("drive.mute", action: action) {
                Image(systemName: muted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(muted ? Theme.red : .white)
                    .frame(width: 60, height: 60)
                    .background(fillColor, in: Circle())
                    .overlay(Circle().strokeBorder(muted ? Theme.red.opacity(0.65) : Color.clear, lineWidth: 2))
                    .shadow(
                        color: muted ? Theme.red.opacity(0.16) : Theme.blue.opacity(0.28),
                        radius: hovering ? 12 : 8,
                        y: 3
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .onHover { hovering = $0 }
            .accessibilityLabel(muted ? "Unmute microphone" : "Mute microphone")
            .accessibilityValue(muted ? "muted" : "unmuted")

            VStack(spacing: 1) {
                Text(muted ? "Unmute" : "Mute")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(muted ? Theme.red : Theme.ink)
                Text("Space")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.muted)
            }
        }
        .frame(width: 76)
    }

    private var fillColor: Color {
        if muted {
            return hovering ? Theme.red.opacity(0.18) : Theme.redSoft
        }
        return hovering ? Theme.blue.opacity(0.9) : Theme.blue
    }
}

/// Warm amber voice orb tuned for the light macOS Relay palette.
struct MacWaveform: View {
    var phase: DrivePhase
    var muted: Bool
    var size: CGFloat = 112

    private let base: [CGFloat] = [14, 34, 58, 76, 48, 68, 40, 24, 12]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: still)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            ZStack {
                Circle()
                    .fill(still ? Theme.chip.opacity(0.55) : Theme.amber.opacity(0.07))
                    .overlay(Circle().stroke(still ? Theme.line.opacity(0.6) : Theme.amber.opacity(0.18), lineWidth: 1))
                    .frame(width: size + 36, height: size + 36)

                Circle()
                    .fill(still ? Theme.chip.opacity(0.85) : Theme.amber.opacity(0.14))
                    .overlay(Circle().stroke(still ? Theme.line : Theme.amber.opacity(0.32), lineWidth: 1))
                    .frame(width: size + 18, height: size + 18)

                Circle()
                    .fill(Theme.card)
                    .overlay(Circle().stroke(still ? Theme.line : Theme.amber.opacity(0.28), lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.05), radius: 8, y: 2)
                    .frame(width: size, height: size)

                HStack(alignment: .center, spacing: 5) {
                    ForEach(base.indices, id: \.self) { i in
                        Capsule()
                            .fill(still ? Theme.line : Theme.amber)
                            .frame(width: 5, height: height(i, t))
                    }
                }
            }
        }
        .frame(width: size + 36, height: size + 36)
        .accessibilityElement()
        .accessibilityLabel(phase == .speaking ? "Agent is speaking" : phase == .thinking ? "Agent is thinking" : muted ? "Microphone muted" : "Listening")
    }

    private var still: Bool {
        phase == .idle || (muted && phase == .listening)
    }

    private func height(_ i: Int, _ t: TimeInterval) -> CGFloat {
        let h = base[i] * size / 140
        switch phase {
        case _ where still: return 6
        case .speaking: return max(6, h * CGFloat(0.55 + 0.45 * sin(t * 7 + Double(i) * 0.9)))
        case .thinking: return max(6, h * CGFloat(0.3 + 0.15 * sin(t * 3 + Double(i) * 0.6)))
        case .listening: return max(6, h * CGFloat(0.28 + 0.22 * abs(sin(t * 4 + Double(i)))))
        case .idle: return 6
        }
    }
}

/// Full voice transcript sheet styled to match the light macOS Relay theme.
struct MacDriveTranscriptView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let d = store.state.drive
        VStack(spacing: 0) {
            HStack {
                Text("Conversation")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                CButton("drive.transcript.done", title: "Done") { store.send(.driveTranscript(false)) }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Theme.card)
            .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !d.heard.isEmpty {
                        section("Hearing you", text: d.heard, id: "drive.transcript.heard")
                    }
                    if let question = d.lastQuestion {
                        section("You", text: question, id: "drive.transcript.question")
                    }
                    if let reply = reply(d) {
                        section(Theme.displayName(d.agent ?? "Agent"), text: reply, id: "drive.transcript.answer")
                    } else if d.phase == .thinking {
                        ProgressView("Waiting for reply…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .background(Theme.ground)
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 380, idealHeight: 440)
        .preferredColorScheme(.light)
    }

    private func section(_ title: String, text: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.amberText)
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(Theme.ink)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .control(id, label: text)
        }
    }

    private func reply(_ d: DriveState) -> String? {
        guard let agent = d.agent else { return d.lastAnswer }
        let thread = store.state.thread(agent)
        if d.lastAnswer != nil {
            return thread.messages.last(where: { $0.id > d.askedAfter && $0.role != .user && $0.status != .streaming })?.text ?? d.lastAnswer
        }
        if let id = thread.streaming.keys.max(), id > d.askedAfter {
            return thread.streaming[id]
        }
        return nil
    }
}

/// Anchors a native AppKit NSMenu directly below a custom SwiftUI pill button.
/// SwiftUI's built-in Menu on macOS collapses multi-view labels into NSPopUpButton
/// (dropping the avatar/name and showing duplicate chevrons).
private struct MacPopUpMenuAnchor: NSViewRepresentable {
    @Binding var trigger: Int
    var agents: [AgentSummary]
    var selected: String?
    var onSelect: (String) -> Void

    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    final class Coordinator: NSObject {
        var lastTrigger = 0
        var selected: String?
        var onSelect: (String) -> Void
        init(selected: String?, onSelect: @escaping (String) -> Void) {
            self.selected = selected
            self.onSelect = onSelect
        }

        @objc func picked(_ sender: NSMenuItem) {
            if let name = sender.representedObject as? String, name != selected {
                onSelect(name)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selected: selected, onSelect: onSelect) }

    func makeNSView(context: Context) -> NSView {
        let view = FlippedView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.selected = selected
        context.coordinator.onSelect = onSelect
        guard trigger != context.coordinator.lastTrigger else { return }
        context.coordinator.lastTrigger = trigger
        guard !agents.isEmpty else { return }

        let menu = NSMenu()
        for entry in MacDriveCopy.agentMenuEntries(for: agents, selected: selected) {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case let .agent(name, title, unreadBadge, isSelected):
                let item = NSMenuItem(
                    title: title,
                    action: #selector(Coordinator.picked(_:)),
                    keyEquivalent: ""
                )
                item.target = context.coordinator
                item.representedObject = name
                item.state = isSelected ? .on : .off
                if let unreadBadge {
                    item.badge = NSMenuItemBadge(string: unreadBadge)
                }
                menu.addItem(item)
            }
        }
        DispatchQueue.main.async {
            guard nsView.window != nil else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: nsView.bounds.height + 4), in: nsView)
        }
    }
}
