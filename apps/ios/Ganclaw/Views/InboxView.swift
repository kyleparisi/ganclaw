import SwiftUI

struct InboxView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let s = store.state
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    FilterBar(selected: s.filter, runningCount: s.runningCount) { store.send(.setFilter($0)) }
                    if s.connection == .disconnected {
                        Label("Reconnecting…", systemImage: "wifi.exclamationmark")
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.muted)
                            .control("inbox.reconnecting")
                    }
                    if s.filter == .needsYou || s.filter == .tasks {
                        OpenItemsView()
                    } else if s.filter == .jobs {
                        JobList(jobs: s.jobs)
                    } else {
                        rows(s)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 120)
            }
            .refreshable { await store.refresh() }

            bottomBar
        }
        .background(Theme.ground.ignoresSafeArea())
        .hidesNavigationBar()
    }

    private var header: some View {
        HStack {
            Text("Agents").font(.system(size: 30, weight: .bold)).tracking(-0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            CButton("inbox.settings") { store.send(.push(.settings)) } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 44, height: 44)
                    .background(Theme.card, in: Circle())
                    .overlay(Circle().stroke(Theme.line))
            }
            .accessibilityLabel("Settings")
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func rows(_ s: AppState) -> some View {
        let rows = s.filter == .all ? s.topLevelAgents : s.inboxRows
        let background = s.filter == .running ? s.backgroundRuns : []
        VStack(spacing: 8) {
            if !s.agentsLoaded {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            } else if rows.isEmpty && background.isEmpty {
                Text(s.filter == .running ? "Nothing is running right now." : s.filter == .needsYou ? "Nothing needs you." : "No agents configured.")
                    .font(.system(size: 15)).foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity).padding(.top, 40)
                    .control("inbox.empty")
            }
            ForEach(rows) { a in
                if s.filter == .all, s.hasReports(a.name) {
                    parentGroup(a, state: s)
                } else {
                    CButton("inbox.row.\(a.name)") { store.openThread(a.name) } label: { AgentRow(agent: a, streaming: s.thread(a.name).streaming) }
                        .buttonStyle(.plain)
                }
            }
            ForEach(background) { run in
                CButton("running.row.\(run.id)") { open(run, state: s) } label: { ActiveRunRow(run: run) }
                    .buttonStyle(.plain)
            }
            if s.filter == .all, !s.jobs.isEmpty {
                CButton("inbox.jobs") { store.send(.push(.jobs)) } label: { JobsSummaryRow(jobs: s.jobs) }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func parentGroup(_ parent: AgentSummary, state s: AppState) -> some View {
        let reports = s.reports(of: parent.name)
        let expanded = s.isParentExpanded(parent.name)
        let rollupUnread = s.rollupUnread(for: parent)
        let ignoredCount = reports.filter(\.isParentIgnored).count
        let activeNeedsYou = reports.contains { !$0.isParentIgnored && $0.needsYou }
        let activeWorking = reports.contains { !$0.isParentIgnored && $0.state.working }
        VStack(spacing: 6) {
            VStack(spacing: 0) {
                CButton("inbox.row.\(parent.name)") { store.openThread(parent.name) } label: {
                    AgentRow(
                        agent: parent,
                        streaming: s.thread(parent.name).streaming,
                        displayUnread: rollupUnread,
                        chrome: false
                    )
                }
                .buttonStyle(.plain)

                Theme.lineSoft.frame(height: 1)

                CButton("inbox.toggle.\(parent.name)") { store.send(.toggleParentExpanded(parent.name)) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 12)
                        Text(reports.count == 1 ? "1 report" : "\(reports.count) reports")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Theme.text2)
                        if !expanded && activeNeedsYou {
                            Circle().fill(Theme.amber).frame(width: 6, height: 6)
                            Text("Needs you")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.amber)
                        } else if !expanded && activeWorking {
                            Circle().fill(Theme.blue).frame(width: 6, height: 6)
                            Text("Running")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.blue)
                        }
                        if ignoredCount > 0 {
                            Text("· \(ignoredCount) ignored")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Text(expanded ? "Hide" : "Show")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.muted)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Hide \(Theme.displayName(parent.name)) reports" : "Show \(Theme.displayName(parent.name)) reports")
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.line))

            if expanded {
                VStack(spacing: 6) {
                    ForEach(reports) { child in
                        HStack(spacing: 8) {
                            CButton("inbox.row.\(child.name)") { store.openThread(child.name) } label: {
                                AgentRow(
                                    agent: child,
                                    streaming: s.thread(child.name).streaming,
                                    compact: true,
                                    ignored: child.isParentIgnored
                                )
                            }
                            .buttonStyle(.plain)

                            CButton("inbox.ignore.\(child.name)") {
                                Task { await store.setParentIgnored(child.name, ignored: !child.isParentIgnored) }
                            } label: {
                                Image(systemName: child.isParentIgnored ? "bell.slash.fill" : "bell")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(child.isParentIgnored ? Theme.muted : Theme.text2)
                                    .frame(width: 38, height: 38)
                                    .background(child.isParentIgnored ? Theme.segment : Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.line))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(child.isParentIgnored
                                ? "Include \(Theme.displayName(child.name)) in \(Theme.displayName(parent.name))"
                                : "Ignore \(Theme.displayName(child.name)) in \(Theme.displayName(parent.name))")
                        }
                        .contextMenu {
                            Button(child.isParentIgnored
                                ? "Include in \(Theme.displayName(parent.name))"
                                : "Ignore in \(Theme.displayName(parent.name))") {
                                Task { await store.setParentIgnored(child.name, ignored: !child.isParentIgnored) }
                            }
                        }
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Theme.line)
                        .frame(width: 2)
                        .padding(.vertical, 6)
                }
                .padding(.leading, 14)
            }
        }
    }

    private func open(_ run: ActiveRun, state s: AppState) {
        if run.kind == "job", let label = run.label, s.jobs.contains(where: { $0.name == label }) {
            store.openJob(label)
        } else if s.agent(run.agent) != nil {
            store.openThread(run.agent)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            CButton("inbox.drive") { Task { await store.startDrive(nil) } } label: {
                HStack(spacing: 10) {
                    Image(systemName: "car.fill").foregroundStyle(Theme.amber)
                    Text("Drive mode").font(.system(size: 16, weight: .semibold))
                }
                .frame(maxWidth: .infinity).frame(height: 60)
                .background(Theme.ink, in: Capsule())
                .foregroundStyle(.white)
                .shadow(color: Theme.ink.opacity(0.22), radius: 12, y: 8)
            }
            CButton("inbox.talk") { Task { await store.startDrive(store.state.sortedAgents.first?.name) } } label: {
                Image(systemName: "mic").font(.system(size: 20, weight: .medium))
                    .frame(width: 60, height: 60)
                    .background(Theme.card, in: Circle())
                    .overlay(Circle().stroke(Theme.line))
                    .foregroundStyle(Theme.ink)
            }
            .accessibilityLabel("Talk to an agent")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }
}

struct FilterBar: View {
    var selected: InboxFilter
    var runningCount: Int = 0
    var select: (InboxFilter) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(InboxFilter.allCases) { f in
                CButton("filter.\(f.rawValue)") { select(f) } label: {
                    HStack(spacing: 5) {
                        Text(f.title)
                        if f == .running && runningCount > 0 {
                            Circle().fill(Theme.blue).frame(width: 6, height: 6)
                        }
                    }
                    .font(.system(size: 13, weight: f == selected ? .semibold : .medium))
                    .foregroundStyle(f == selected ? Theme.ink : Color(hex: 0x55565B))
                    .frame(maxWidth: .infinity).frame(height: 36)
                    .background(f == selected ? Theme.card : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .shadow(color: .black.opacity(f == selected ? 0.06 : 0), radius: 1, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(f == selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.segment, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct AgentRow: View {
    var agent: AgentSummary
    var streaming: [Int64: String] = [:]
    var displayUnread: Int? = nil
    var chrome: Bool = true
    var compact: Bool = false
    var ignored: Bool = false

    private var unreadCount: Int {
        max(0, displayUnread ?? agent.unread)
    }

    private var idle: Bool {
        guard chrome, !agent.state.working, !agent.needsYou, unreadCount == 0 else { return false }
        guard let last = agent.lastMessage else { return true }
        return Date().timeIntervalSince(last.createdAt) > 86400
    }

    var body: some View {
        let row = HStack(alignment: idle ? .center : .top, spacing: compact ? 10 : 12) {
            AgentAvatar(name: agent.name, size: compact ? 36 : 44, dim: idle || ignored)
            VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(Theme.displayName(agent.name))
                        .font(.system(size: compact ? 15 : 16, weight: .semibold))
                        .foregroundStyle((idle || ignored) ? Theme.text2 : Theme.ink)
                        .lineLimit(1)
                    if ignored {
                        Text("Ignored")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.muted)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.segment, in: Capsule())
                            .control("inbox.ignored.\(agent.name)", label: "Ignored")
                    }
                    Spacer()
                    if let badge = AgentSummary.unreadBadgeText(unreadCount) {
                        Text(badge)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(ignored ? Theme.muted : Theme.blue, in: Capsule())
                            .accessibilityLabel(unreadCount == 1 ? "1 unread message" : "\(unreadCount) unread messages")
                            .control("inbox.unread.\(agent.name)", label: badge)
                    }
                    if agent.state.working {
                        Text("Running").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.blue)
                    } else if let last = agent.lastMessage, !idle {
                        Text(last.createdAt.shortAgo()).font(.system(size: 12)).foregroundStyle(Theme.muted)
                    }
                }
                preview
                    .font(.system(size: compact ? 13 : 14))
                    .foregroundStyle((idle || ignored) ? Theme.muted : Theme.text2)
                    .lineLimit(1)
                if !idle { chips }
            }
        }
        .padding(compact ? 11 : 14)
        .opacity(ignored ? 0.72 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)

        if chrome {
            let radius: CGFloat = compact ? 14 : 18
            row
                .background(idle ? Color.clear : Theme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .stroke(idle ? Color(hex: 0xD6D3CB) : Theme.line, style: StrokeStyle(lineWidth: 1, dash: idle ? [5, 4] : []))
                }
        } else {
            row
        }
    }

    @ViewBuilder
    private var preview: some View {
        if agent.state.working {
            if let text = streaming.values.first, !text.isEmpty {
                Text(text.replacingOccurrences(of: "\n", with: " "))
            } else {
                Text(agent.state.detail ?? "Working")
            }
        } else if let last = agent.lastMessage {
            if !last.files.isEmpty && last.text.isEmpty {
                Label(last.files.count == 1 ? "Sent \(last.files[0].name)" : "Sent \(last.files.count) files", systemImage: "paperclip")
            } else {
                Text((last.role == .user ? "You: " : "") + last.text.replacingOccurrences(of: "\n", with: " "))
            }
        } else {
            Text("No messages yet")
        }
    }

    @ViewBuilder
    private var chips: some View {
        let last = agent.lastMessage
        let action = agent.needsYou ? last?.pendingActions.first : nil
        let file = last?.files.first
        if action != nil || file != nil || last?.status == .error {
            HStack(spacing: 6) {
                if let action {
                    chip(action, fg: Theme.amberText, bg: Theme.amberChip, bold: true)
                }
                if last?.status == .error {
                    chip("Failed", fg: Theme.red, bg: Theme.redSoft, bold: true)
                }
                if let file {
                    chip(file.name, fg: Theme.text2, bg: Theme.chip, mono: true)
                }
            }
            .padding(.top, 4)
        }
    }

    private func chip(_ text: String, fg: Color, bg: Color, bold: Bool = false, mono: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 12, weight: bold ? .semibold : .regular, design: mono ? .monospaced : .default))
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(bg, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct JobsSummaryRow: View {
    var jobs: [JobSummary]

    var body: some View {
        let problems = jobs.filter { $0.problems > 0 }.count
        let quiet = jobs.count - problems
        HStack(spacing: 12) {
            Image(systemName: "clock").font(.system(size: 18)).foregroundStyle(Theme.text2)
            VStack(alignment: .leading, spacing: 1) {
                Text("Scheduled · \(jobs.count) \(jobs.count == 1 ? "job" : "jobs")").font(.system(size: 15, weight: .semibold))
                Text(problems == 0 ? "All ran quietly" : "\(quiet) ran quietly · \(problems) \(problems == 1 ? "warning" : "warnings")")
                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
            }
            Spacer()
            if problems > 0 {
                Text("\(problems)").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.amberText)
                    .padding(.horizontal, 6).frame(minWidth: 22, minHeight: 22)
                    .background(Theme.amberChip, in: Capsule())
            }
            Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .background(Theme.segment, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .foregroundStyle(Theme.ink)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct ActiveRunRow: View {
    var run: ActiveRun

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AgentAvatar(name: run.agent, dim: false)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Theme.displayName(run.agent))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    if run.isRunning {
                        Text(run.startedAt, style: .timer)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Theme.muted)
                        Text("Running")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.blue)
                    } else {
                        Text("Queued")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.amberText)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(run.kindTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.blue)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.blueSoft, in: RoundedRectangle(cornerRadius: 6))
                    if let label = run.label, !label.isEmpty {
                        Text(jobTitle(label))
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.text2)
                            .lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.line))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        if let progress = run.progress, !progress.isEmpty { return progress }
        return run.isRunning ? "Working" : "Waiting in queue"
    }
}

/// Shared Running view used by the Mac sidebar and Route.running.
struct RunningView: View {
    @Environment(AppStore.self) private var store
    var onOpenAgent: ((String) -> Void)?
    var onOpenJob: ((String) -> Void)?
    @State private var showHistory = false

    var body: some View {
        let s = store.state
        let workingAgents = s.sortedAgents.filter { $0.state.working }
        let background = s.backgroundRuns
        VStack(alignment: .leading, spacing: 12) {
            if workingAgents.isEmpty && background.isEmpty {
                Text("Nothing is running right now.")
                    .font(.system(size: 15)).foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity).padding(.top, 40)
                    .control("running.empty")
            }
            ForEach(workingAgents) { a in
                CButton("running.agent.\(a.name)") { openAgent(a.name) } label: {
                    AgentRow(agent: a, streaming: s.thread(a.name).streaming)
                }
                .buttonStyle(.plain)
            }
            ForEach(background) { run in
                CButton("running.row.\(run.id)") { open(run, state: s) } label: {
                    ActiveRunRow(run: run)
                }
                .buttonStyle(.plain)
            }
            CButton("running.history", title: showHistory ? "Hide background task history" : "Background task history") {
                showHistory.toggle()
            }
            .padding(.top, 8)
            if showHistory {
                TaskList()
            }
        }
    }

    private func openAgent(_ agent: String) {
        if let onOpenAgent { onOpenAgent(agent) } else { store.openThread(agent) }
    }

    private func open(_ run: ActiveRun, state s: AppState) {
        if run.kind == "job", let label = run.label, s.jobs.contains(where: { $0.name == label }) {
            if let onOpenJob { onOpenJob(label) } else { store.openJob(label) }
        } else if s.agent(run.agent) != nil {
            openAgent(run.agent)
        }
    }
}
