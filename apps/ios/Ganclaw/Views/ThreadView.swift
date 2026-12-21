import SwiftUI

struct ThreadView: View {
    var agent: String
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var unreadBoundary: Int64?
    @State private var capturedBoundary = false
    @State private var positionedAtEntry = false
    @State private var nearBottom = false
    @State private var recorder = VoiceRecorder()
    @State private var composerFocused = false

    var body: some View {
        let t = store.state.thread(agent)
        VStack(spacing: 0) {
            header
            messages(t)
            if let rid = t.replyTo { replyBar(rid, t) }
            if t.replyTo == nil, t.draftAttachments.isEmpty, !recorder.recording {
                let suggestions = SlashCommand.suggestions(for: t.draft, commands: store.state.commands)
                if !suggestions.isEmpty {
                    SlashCommandSuggestions(commands: suggestions) { command in
                        store.send(.draft(agent, "/" + command.name))
                        composerFocused = true
                    }
                }
            }
            composer(t)
        }
        .background(Theme.ground.ignoresSafeArea())
        .hidesNavigationBar()
        .task(id: agent) {
            if !capturedBoundary {
                if (store.state.agent(agent)?.unreadCount ?? 0) > 0 {
                    unreadBoundary = store.state.agent(agent)?.lastReadId ?? 0
                }
                capturedBoundary = true
            }
            if !t.loaded { await store.loadThread(agent) }
        }
        // The thread is read after staying within the 48-point bottom buffer
        // for 1 second. Leaving the buffer, backgrounding the app, or a new or
        // finished message restarts the wait.
        .task(id: "\(nearBottom)-\(scenePhase)-\(t.messages.last?.id ?? 0)-\(t.messages.last?.status.rawValue ?? "")") {
            guard nearBottom, scenePhase == .active, let last = t.messages.last else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            await store.markRead(agent, through: last.id)
        }
        // Starting to type counts as having read the conversation.
        .onChange(of: composerFocused) { _, focused in if focused { markLatestRead(t) } }
        // Resign focus when another route (such as a tapped notification) pushes
        // over this thread or this thread pops; UIKit otherwise restores first
        // responder mid-pop without recomputing SwiftUI's keyboard safe area.
        .onChange(of: store.state.path) { _, path in
            if path.last != .thread(agent) { composerFocused = false }
        }
    }

    // MARK: Header

    private var header: some View {
        let summary = store.state.agent(agent)
        let st = summary?.state ?? .idle
        return HStack(spacing: 8) {
            CButton("thread.back") { store.send(.pop) } label: {
                Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
            }
            .foregroundStyle(Theme.ink)
            .accessibilityLabel("Back to agents")
            AgentAvatar(name: agent, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(Theme.displayName(agent))
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                let status = st.working ? "Working · \((st.detail ?? "working").lowercased())" : statusLine(summary)
                Text(status)
                    .font(.system(size: 12, weight: st.working ? .medium : .regular))
                    .foregroundStyle(st.working ? Theme.blue : Theme.muted)
                    .lineLimit(1)
                    .control("thread.status", label: status)
            }
            Spacer()
            Menu {
                if st.working {
                    Button("Stop", systemImage: "stop.circle") { Task { await store.stop(agent) } }
                }
                Button("New conversation", systemImage: "arrow.counterclockwise") { Task { await store.reset(agent) } }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).frame(width: 40, height: 40)
            }
            .foregroundStyle(Theme.ink)
            .accessibilityLabel("Thread options")
            .control("thread.menu")
            CButton("thread.audio") { Task { await store.startDrive(agent) } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "headphones").foregroundStyle(Theme.amber)
                    Text("Audio").font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 14).frame(height: 40)
                .background(Theme.ink, in: Capsule())
                .foregroundStyle(.white)
            }
            .accessibilityLabel("Switch to drive mode")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }

    private func statusLine(_ s: AgentSummary?) -> String {
        guard let last = s?.lastMessage else { return "Idle" }
        return "Idle · \(last.createdAt.shortAgo())"
    }

    // MARK: Messages

    private func messages(_ t: ThreadState) -> some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                ScrollView {
                    // Not lazy: a lazy stack can't scroll to the newest message
                    // when history arrives after the view appears. Threads load
                    // a page of 100.
                    VStack(spacing: 10) {
                        if t.loading && t.messages.isEmpty {
                            ProgressView().padding(.top, 40)
                        }
                        if let e = t.error, t.messages.isEmpty {
                            Text(e).font(.system(size: 14)).foregroundStyle(Theme.muted).padding(.top, 40)
                        }
                        if t.loaded && t.messages.isEmpty {
                            Text("Say hello to \(Theme.displayName(agent)).").font(.system(size: 15)).foregroundStyle(Theme.muted).padding(.top, 40)
                                .control("thread.empty")
                        }
                        ForEach(Array(t.messages.enumerated()), id: \.element.id) { i, m in
                            if i == 0 || !Calendar.current.isDate(t.messages[i - 1].createdAt, equalTo: m.createdAt, toGranularity: .hour) {
                                Text(dayLabel(m.createdAt)).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.muted).padding(.top, 4)
                            }
                            if m.id == firstUnread(t) {
                                HStack {
                                    Theme.blue.frame(height: 1)
                                    Text("New messages").font(.system(size: 12, weight: .semibold)).fixedSize()
                                    Theme.blue.frame(height: 1)
                                }
                                .foregroundStyle(Theme.blue)
                                .id("unread")
                                .control("thread.unreadDivider")
                            }
                            MessageRow(message: m, streamed: t.streaming[m.id], replyTo: m.replyTo.flatMap { store.state.quoted($0, in: agent) }) {
                                store.send(.replyTo(agent, m.id))
                                composerFocused = true
                            }
                                .id(m.id)
                        }
                        if store.state.agent(agent)?.state.working == true, t.streaming.isEmpty, t.messages.last?.role == .user {
                            TypingBubble().frame(maxWidth: .infinity, alignment: .leading).id("typing")
                        }
                        Color.clear.frame(height: 4).id("bottom")
                            .background(GeometryReader { geometry in
                                let frame = geometry.frame(in: .named("thread-scroll"))
                                // Share the 48-point buffer for read visibility, the jump
                                // control, and following new content.
                                Color.clear.preference(key: ThreadNearBottom.self,
                                    value: frame.minY >= -48 && frame.maxY <= viewport.size.height + 48)
                            })
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                }
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .coordinateSpace(name: "thread-scroll")
                .onPreferenceChange(ThreadNearBottom.self) { nearBottom = $0 }
                .onAppear { scrollToEntry(proxy, t) }
                .onChange(of: t.loaded) { _, _ in scrollToEntry(proxy, t) }
                .onChange(of: capturedBoundary) { _, _ in scrollToEntry(proxy, t) }
                .onChange(of: t.messages.last?.id) { _, _ in if nearBottom { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } } }
                .onChange(of: t.streaming) { _, _ in if nearBottom { proxy.scrollTo("bottom", anchor: .bottom) } }
                .overlay(alignment: .bottom) {
                    if !nearBottom && t.loaded && !t.messages.isEmpty {
                        // Padding, background and hit shape go inside the button so the
                        // whole pill is tappable, not only the text.
                        CButton("thread.latest") {
                            withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                        } label: {
                            Text("Jump to latest")
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(Theme.card, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .padding(.bottom, 8)
                    }
                }
                .control("thread.messages", scroll: { to in
                    switch to {
                    case .top: if let first = t.messages.first { proxy.scrollTo(first.id, anchor: .top) }
                    case .bottom: proxy.scrollTo("bottom", anchor: .bottom)
                    }
                })
            }
        }
    }

    /// Marks everything loaded as read: the user is engaging with the thread.
    private func markLatestRead(_ t: ThreadState) {
        guard scenePhase == .active, let last = t.messages.last else { return }
        Task { await store.markRead(agent, through: last.id) }
    }

    private func firstUnread(_ t: ThreadState) -> Int64? {
        guard let boundary = unreadBoundary else { return nil }
        return t.messages.first { $0.id > boundary && $0.role != .user && $0.status != .streaming }?.id
    }

    private func scrollToEntry(_ proxy: ScrollViewProxy, _ t: ThreadState) {
        guard !positionedAtEntry, capturedBoundary, t.loaded else { return }
        positionedAtEntry = true
        DispatchQueue.main.async {
            if firstUnread(t) != nil { proxy.scrollTo("unread", anchor: .top) }
            else { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func dayLabel(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(d) { return "Today \(time)" }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday \(time)" }
        return d.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    // MARK: Composer

    private func replyBar(_ id: Int64, _ t: ThreadState) -> some View {
        HStack(spacing: 8) {
            Theme.blue.frame(width: 3).clipShape(Capsule())
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.blue)
                Text(store.state.quoted(id, in: agent)?.replyPreview ?? "a message").font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Spacer()
            CButton("thread.cancelReply") { store.send(.replyTo(agent, nil)) } label: { Image(systemName: "xmark").frame(width: 36, height: 36) }
                .foregroundStyle(Theme.text2)
                .accessibilityLabel("Cancel reply")
        }
        .frame(height: 44)
        .padding(.horizontal, 14)
        .background(Theme.card)
        .control("thread.replyBar")
    }

    private func composer(_ t: ThreadState) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            CButton("composer.attach") { store.send(.attachOpen(agent)) } label: {
                Image(systemName: "plus").font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(Theme.card, in: Circle())
                    .overlay(Circle().stroke(Theme.line))
                    .foregroundStyle(Theme.ink)
            }
            .accessibilityLabel("Add attachment")

            VStack(alignment: .leading, spacing: 0) {
                if !t.draftAttachments.isEmpty {
                    ComposerAttachmentsStrip(agent: agent, items: t.draftAttachments)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    if recorder.recording {
                        HStack(spacing: 8) {
                            Circle().fill(Theme.red).frame(width: 8, height: 8)
                            Text("Recording \(recorder.elapsedText)").font(.system(size: 15, design: .monospaced)).foregroundStyle(Theme.ink)
                            Spacer()
                            CButton("composer.cancelRecording", title: "Cancel") { recorder.cancel() }.font(.system(size: 14, weight: .medium))
                        }
                        .padding(.leading, 16).frame(minHeight: 42)
                    } else {
                        ComposerTextView(
                            text: Binding(get: { store.state.thread(agent).draft }, set: { store.send(.draft(agent, $0)) }),
                            focused: $composerFocused,
                            placeholder: "Message \(Theme.displayName(agent))",
                            predictiveText: store.state.predictiveText,
                            pasteboard: store.platform.pasteboard,
                            onImage: { image in
                                store.addDraftAttachment(agent: agent, name: image.name, mime: image.mime, data: image.data)
                            }
                        )
                            .overlay(alignment: .topLeading) {
                                if t.draft.isEmpty {
                                    Text("Message \(Theme.displayName(agent))")
                                        .font(.system(size: 15))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.leading, 16).padding(.vertical, 11)
                            .accessibilityLabel("Message")
                            // /tap focuses the field, as a finger would.
                            .control("composer.text", action: { composerFocused = true })
                    }
                    CButton("composer.mic") { toggleRecording() } label: {
                        Image(systemName: recorder.recording ? "stop.fill" : "mic")
                            .font(.system(size: 18))
                            .frame(width: 36, height: 42)
                            .foregroundStyle(recorder.recording ? Theme.red : Theme.text2)
                    }
                    .accessibilityLabel(recorder.recording ? "Stop and send voice note" : "Record voice note")
                    .padding(.trailing, 4)
                }
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.line))

            CButton("composer.send") { Task { await store.sendDraft(agent) } } label: {
                Image(systemName: "arrow.up").font(.system(size: 18, weight: .bold))
                    .frame(width: 44, height: 44)
                    .background(t.canSend ? Theme.blue : Theme.blue.opacity(0.4), in: Circle())
                    .foregroundStyle(.white)
            }
            .disabled(!t.canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 8)
        .background(Theme.ground)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    private func toggleRecording() {
        if recorder.recording {
            guard let data = recorder.stop() else { return }
            let agent = self.agent
            Task {
                guard let api = store.api else { return }
                do {
                    let f = try await api.upload(agent: agent, name: "voice-note.m4a", mime: "audio/mp4", data: data)
                    await store.sendMessage(agent, text: "", fileIDs: [f.id], replyTo: store.state.thread(agent).replyTo, voice: false)
                } catch {
                    store.send(.banner(store.describe(error)))
                }
            }
        } else {
            Task {
                do {
                    try await recorder.start(store.platform.recorder)
                } catch {
                    store.send(.banner(store.describe(error)))
                }
            }
        }
    }
}

private struct ThreadNearBottom: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
