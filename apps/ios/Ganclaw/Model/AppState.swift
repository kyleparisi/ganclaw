import Foundation

// The app is a projection of AppState. Every change is an Action applied by
// `AppState.apply`, a pure function: no I/O, no clocks except what actions
// carry. Views render from state and dispatch actions; AppStore runs the
// side effects (network, speech) and feeds their results back as actions.
// The control server reads the same state, so tests see what the UI sees.

enum Route: Codable, Hashable {
    case thread(String)
    case settings
    case voiceSettings
    case jobs
    case job(String)
    /// The Mac sidebar's Running page (iOS shows running work as an inbox filter).
    case running
    /// The Mac sidebar's Open items page (iOS shows them as an inbox filter).
    case openItems
}

/// Whether this phone gets push notifications. `on` means the server has
/// this phone's APNs token, not just that iOS allows alerts.
enum NotificationStatus: String, Codable {
    /// Not checked yet (launch, or the Mac where there's no push).
    case unknown
    /// Never asked, or the server has no registration.
    case off
    /// Asked iOS / waiting for the token / sending it to the server.
    case enabling
    case on
    /// The user said no in the system prompt or system Settings.
    case denied
    case failed
}

enum InboxFilter: String, Codable, CaseIterable, Identifiable {
    case all, running, needsYou, jobs, tasks
    static var allCases: [InboxFilter] { [.all, .running, .needsYou, .jobs] }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All"
        case .running: "Running"
        case .needsYou: "Open items"
        case .jobs: "Jobs"
        case .tasks: "Tasks"
        }
    }
}

enum ConnectionStatus: String, Codable {
    case unpaired, connecting, connected, disconnected
}

struct PairingState: Codable, Equatable {
    var server = ""
    var code = ""
    var busy = false
    var error: String?
}

struct ThreadState: Codable, Equatable {
    var messages: [AppMessage] = []
    var loaded = false
    var loading = false
    var error: String?
    var draft = ""
    /// Images staged inline in the composer, sent together with `draft`.
    var draftAttachments: [PendingAttachment] = []
    /// The message the next send answers (set by "Ask about this run").
    var replyTo: Int64?
    /// Text streamed so far for replies still being written, by message ID.
    var streaming: [Int64: String] = [:]
    var sending = false
    /// The latest message this device successfully sent in this thread.
    var lastSentMessageID: Int64?
    /// Live updates received while a history request is in flight.
    var pendingMessages: [AppMessage] = []

    func message(_ id: Int64) -> AppMessage? { messages.first { $0.id == id } }

    var hasUploadingAttachments: Bool { draftAttachments.contains(where: \.uploading) }
    var hasFailedAttachments: Bool { draftAttachments.contains { $0.error != nil } }

    var canSend: Bool {
        guard !sending, !hasUploadingAttachments, !hasFailedAttachments else { return false }
        let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !draftAttachments.isEmpty && draftAttachments.allSatisfy { $0.file != nil }
        return hasText || hasAttachments
    }
}

struct PendingAttachment: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var mime: String
    var size: Int64
    var file: AppFile?
    var error: String?
    var uploading: Bool { file == nil && error == nil }
}

struct AttachState: Codable, Equatable {
    var presented = false
    var agent: String?
    var pending: [PendingAttachment] = []
    var note = ""
    var sending = false

    var ready: Bool { !pending.isEmpty && pending.allSatisfy { $0.file != nil } }
}

enum DrivePhase: String, Codable {
    case idle, listening, thinking, speaking
}

struct DriveState: Codable, Equatable {
    var active = false
    var agent: String?
    var muted = false
    var shortAnswers = true
    var liveRealtime = false
    var realtimeSessionID: String?
    var phase: DrivePhase = .idle
    /// Live transcript of what the user is saying.
    var heard = ""
    var lastQuestion: String?
    var lastAnswer: String?
    /// True when the last reply had details beyond the spoken part.
    var transcriptPresented = false
    var agentPickerPresented = false
    var detailsSaved = false
    /// Replies newer than this message ID are spoken.
    var askedAfter: Int64 = 0
    var error: String?
}

struct AppState: Codable, Equatable {
    var connection: ConnectionStatus = .unpaired
    var server: URL?
    var deviceName: String?
    var pairing = PairingState()

    var commands: [SlashCommand] = SlashCommand.builtIn
    var agents: [AgentSummary] = []
    var agentsLoaded = false
    var expandedParents: Set<String> = []
    var filter: InboxFilter = .all
    var threads: [String: ThreadState] = [:]
    var activeRuns: [ActiveRun] = []
    var jobs: [JobSummary] = []
    var jobRuns: [String: [AppMessage]] = [:]

    var path: [Route] = []
    var attach = AttachState()
    var drive = DriveState()
    var speechPreferences = SpeechPreferences()
    var serverTTSAvailable = false
    var serverRealtimeAvailable = false
    var predictiveText = true

    var toast: String?
    /// Identifies the copy block whose button shows "Copied".
    var copiedBlock: String?
    var banner: String?
    var notifications = NotificationStatus.unknown
    /// Why turning notifications on failed, shown under the setting.
    var notificationError: String?

    // MARK: Derived

    var currentScreen: String {
        if connection == .unpaired { return "pair" }
        if drive.active { return "drive" }
        if attach.presented { return "attach" }
        switch path.last {
        case .thread(let a): return "thread:\(a)"
        case .settings: return "settings"
        case .voiceSettings: return "settings:voice"
        case .jobs: return "jobs"
        case .job(let j): return "job:\(j)"
        case .running: return "running"
        case .openItems: return "open-items"
        case nil: return "inbox"
        }
    }

    func thread(_ agent: String) -> ThreadState { threads[agent] ?? ThreadState() }

    func agent(_ name: String) -> AgentSummary? { agents.first { $0.name == name } }

    /// Inbox rows in display order: needs-you first, then working agents,
    /// then by latest activity, with agents that have never talked last.
    var sortedAgents: [AgentSummary] {
        agents.sorted(by: Self.compareInboxOrder)
    }

    /// Direct reports of `parent` in inbox order.
    func reports(of parent: String) -> [AgentSummary] {
        sortedAgents.filter { $0.parent == parent }
    }

    /// Active (non-ignored) direct reports of `parent` in inbox order.
    func activeReports(of parent: String) -> [AgentSummary] {
        reports(of: parent).filter { !$0.isParentIgnored }
    }

    func hasReports(_ parent: String) -> Bool {
        agents.contains { $0.parent == parent }
    }

    func isParentExpanded(_ parent: String) -> Bool {
        expandedParents.contains(parent)
    }

    /// Unread count displayed on a top-level agent row: rolls up active
    /// (non-ignored) direct reports while collapsed, and shows only the
    /// agent's own unread count while expanded to avoid double-counting.
    func rollupUnread(for agent: AgentSummary) -> Int {
        guard hasReports(agent.name), !isParentExpanded(agent.name) else { return agent.unread }
        return agent.unread + activeReports(of: agent.name).reduce(0) { $0 + $1.unread }
    }

    /// Top-level agents for the nested Agents list (agents with no parent, plus
    /// any orphaned agent whose parent isn't in `agents`). Parents sort using
    /// their rolled-up active-report activity so an urgent report surfaces its
    /// collapsed parent.
    var topLevelAgents: [AgentSummary] {
        let names = Set(agents.map(\.name))
        let roots = agents.filter { a in
            guard let p = a.parent, !p.isEmpty else { return true }
            return !names.contains(p)
        }
        func key(_ a: AgentSummary) -> (rank: Int, lastID: Int64, name: String) {
            let children = agents.filter { $0.parent == a.name && !$0.isParentIgnored }
            let needsYou = a.needsYou || children.contains(where: \.needsYou)
            let working = a.state.working || children.contains { $0.state.working }
            var lastID = a.lastMessage?.id ?? 0
            var hasMessage = a.lastMessage != nil
            for c in children {
                if let m = c.lastMessage {
                    hasMessage = true
                    if m.id > lastID { lastID = m.id }
                }
            }
            let rank = needsYou ? 0 : working ? 1 : hasMessage ? 2 : 3
            return (rank, lastID, a.name)
        }
        let keyed = roots.map { ($0, key($0)) }
        return keyed.sorted { lhs, rhs in
            let (ka, kb) = (lhs.1, rhs.1)
            if ka.rank != kb.rank { return ka.rank < kb.rank }
            if ka.lastID != kb.lastID { return ka.lastID > kb.lastID }
            return ka.name < kb.name
        }.map(\.0)
    }

    /// Agents ordered for the Drive Mode switcher: agents with unread messages
    /// first, followed by the rest, each group in inbox order.
    var driveSelectorAgents: [AgentSummary] {
        agents.sorted { a, b in
            let (ua, ub) = (a.unread > 0, b.unread > 0)
            if ua != ub { return ua }
            return Self.compareInboxOrder(a, b)
        }
    }

    /// Unread messages across agents other than the active Drive Mode agent.
    var driveOtherUnreadCount: Int {
        agents.reduce(0) { total, agent in
            agent.name == drive.agent ? total : total + agent.unread
        }
    }

    private static func compareInboxOrder(_ a: AgentSummary, _ b: AgentSummary) -> Bool {
        func rank(_ s: AgentSummary) -> Int { s.needsYou ? 0 : s.state.working ? 1 : s.lastMessage == nil ? 3 : 2 }
        let (ra, rb) = (rank(a), rank(b))
        if ra != rb { return ra < rb }
        let (ta, tb) = (a.lastMessage?.id ?? 0, b.lastMessage?.id ?? 0)
        if ta != tb { return ta > tb }
        return a.name < b.name
    }

    var inboxRows: [AgentSummary] {
        switch filter {
        case .all, .jobs: sortedAgents
        case .tasks: []
        case .running: sortedAgents.filter { $0.state.working }
        case .needsYou: sortedAgents.filter { $0.needsYou }
        }
    }

    /// Active turns across ganclaw that aren't already shown as a working app-chat row.
    var backgroundRuns: [ActiveRun] {
        activeRuns.filter { run in
            let representsAppThread = run.appThread ?? (run.kind == "app")
            return !(representsAppThread && agent(run.agent)?.state.working == true)
        }
    }

    var runningCount: Int {
        agents.filter(\.state.working).count + backgroundRuns.count
    }

    /// A message a thread quotes. "Ask about this run" replies to a job run,
    /// which lives in Jobs rather than in the conversation.
    func quoted(_ id: Int64, in agent: String) -> AppMessage? {
        thread(agent).message(id)
            ?? jobRuns.values.lazy.flatMap { $0 }.first { $0.id == id }
            ?? jobs.first { $0.lastRun.id == id }?.lastRun
    }

    var totalUnread: Int { agents.reduce(0) { $0 + ($1.unreadCount ?? 0) } }

    var jobProblems: Int { jobs.reduce(0) { $0 + ($1.problems > 0 ? 1 : 0) } }

    // MARK: Actions

    enum Action: Equatable {
        case speechPreferences(SpeechPreferences)
        case serverCapabilitiesLoaded(ServerCapabilities)
        case predictiveText(Bool)
        case pairFields(server: String, code: String)
        case pairStarted
        case pairFailed(String)
        case paired(server: URL, deviceName: String)
        case unpaired(reason: String?)
        case connection(ConnectionStatus)

        case commandsLoaded([SlashCommand])
        case agentsLoaded([AgentSummary])
        case readState(String, ReadState)
        case threadLoading(String)
        case threadLoaded(String, [AppMessage], AgentState)
        case threadFailed(String, String)
        case jobsLoaded([JobSummary])
        case jobRunsLoaded(String, [AppMessage])
        case activeRunsLoaded([ActiveRun])
        case event(ServerEvent)

        case setFilter(InboxFilter)
        case toggleParentExpanded(String)
        case agentParentIgnored(String, Bool)
        case setPath([Route])
        case push(Route)
        case pop

        case draft(String, String)
        case draftAttachmentAdded(String, PendingAttachment)
        case draftAttachmentRemoved(String, String)
        case draftAttachmentUploaded(String, String, AppFile)
        case draftAttachmentFailed(String, String, String)
        case draftAttachmentRetrying(String, String)
        case draftAttachmentsCleared(String, Set<String>)
        case replyTo(String, Int64?)
        case sending(String, Bool)
        case sent(AppMessage)

        case attachOpen(String)
        case attachClose
        case attachAdded(PendingAttachment)
        case attachRemoved(String)
        case attachUploaded(String, AppFile)
        case attachFailed(String, String)
        case attachNote(String)
        case attachSending(Bool)

        case driveStart(String)
        case driveExit
        case driveTranscript(Bool)
        case driveAgentPicker(Bool)
        case driveAgent(String)
        case driveMuted(Bool)
        case driveShortAnswers(Bool)
        case drivePhase(DrivePhase)
        case driveHeard(String)
        case driveAsked(String, after: Int64)
        case driveAnswered(String, details: Bool)
        case driveRealtimeMode(Bool, sessionID: String?)
        case driveRealtimeTranscriptDelta(role: String, delta: String)
        case driveRealtimeTranscriptDone(role: String, text: String)
        case driveClearPendingReply
        case driveError(String?)

        case toast(String?)
        case copied(String?)
        case banner(String?)
        case notifications(NotificationStatus, error: String? = nil)
    }

    mutating func apply(_ action: Action) {
        switch action {
        case .speechPreferences(let preferences): speechPreferences = preferences
        case .serverCapabilitiesLoaded(let capabilities):
            serverTTSAvailable = capabilities.tts
            serverRealtimeAvailable = capabilities.realtime
        case .predictiveText(let enabled): predictiveText = enabled
        case let .pairFields(server, code):
            pairing.server = server
            pairing.code = code
            pairing.error = nil
        case .pairStarted:
            pairing.busy = true
            pairing.error = nil
        case .pairFailed(let msg):
            pairing.busy = false
            pairing.error = msg
        case let .paired(server, name):
            self.server = server
            deviceName = name
            pairing = PairingState()
            connection = .connecting
        case .unpaired(let reason):
            let savedSpeech = speechPreferences
            let savedPredictiveText = predictiveText
            self = AppState()
            speechPreferences = savedSpeech
            predictiveText = savedPredictiveText
            pairing.error = reason
        case .connection(let s):
            if connection != .unpaired {
                connection = s
                if s == .disconnected { activeRuns = [] }
            }

        case .commandsLoaded(let commands):
            self.commands = commands
        case .agentsLoaded(let list):
            // A GET started before a read event may finish after it. Preserve
            // the newer shared cursor rather than restoring stale unread state.
            agents = list.map { incoming in
                var value = incoming
                if let previous = agent(incoming.name),
                   (previous.lastReadId ?? 0) > (incoming.lastReadId ?? 0) {
                    value.lastReadId = previous.lastReadId
                    value.unreadCount = previous.unreadCount
                }
                // Likewise a message event newer than the snapshot (e.g. one
                // arriving while the reconnect refresh is in flight) wins.
                if let previous = agent(incoming.name)?.lastMessage,
                   previous.id > (incoming.lastMessage?.id ?? 0) {
                    value.lastMessage = previous
                }
                return value
            }
            agentsLoaded = true
        case .threadLoading(let a):
            threads[a, default: ThreadState()].loading = true
        case let .threadLoaded(a, msgs, st):
            var t = thread(a)
            t.messages = msgs
            // A snapshot can predate events delivered while the request was
            // in flight. Replay them after it, including updates to the same ID.
            for message in t.pendingMessages {
                if let i = t.messages.firstIndex(where: { $0.id == message.id }) {
                    if message.updatedAt >= t.messages[i].updatedAt { t.messages[i] = message }
                } else {
                    let i = t.messages.firstIndex(where: { $0.id > message.id }) ?? t.messages.endIndex
                    t.messages.insert(message, at: i)
                }
            }
            t.pendingMessages = []
            t.loaded = true
            t.loading = false
            t.error = nil
            threads[a] = t
            setState(a, st)
            if let last = t.messages.last { noteLast(last) }
        case let .threadFailed(a, msg):
            threads[a, default: ThreadState()].loading = false
            threads[a, default: ThreadState()].pendingMessages = []
            threads[a, default: ThreadState()].error = msg
        case let .readState(agent, read):
            applyRead(agent, read)
        case .jobsLoaded(let j):
            jobs = j
        case let .jobRunsLoaded(job, runs):
            jobRuns[job] = runs
        case .activeRunsLoaded(let runs):
            activeRuns = runs
        case .event(let e):
            applyEvent(e)

        case .setFilter(let f):
            filter = f
        case .toggleParentExpanded(let parent):
            if expandedParents.contains(parent) {
                expandedParents.remove(parent)
            } else {
                expandedParents.insert(parent)
            }
        case let .agentParentIgnored(name, ignored):
            if let i = agents.firstIndex(where: { $0.name == name }) {
                agents[i].parentIgnored = ignored
            }
        case .setPath(let p):
            path = p
        case .push(let r):
            path.append(r)
        case .pop:
            if !path.isEmpty { path.removeLast() }

        case let .draft(a, text):
            threads[a, default: ThreadState()].draft = text
        case let .draftAttachmentAdded(a, p):
            threads[a, default: ThreadState()].draftAttachments.append(p)
        case let .draftAttachmentRemoved(a, id):
            threads[a]?.draftAttachments.removeAll { $0.id == id }
        case let .draftAttachmentUploaded(a, id, f):
            if let i = threads[a]?.draftAttachments.firstIndex(where: { $0.id == id }) {
                threads[a]?.draftAttachments[i].file = f
                threads[a]?.draftAttachments[i].error = nil
            }
        case let .draftAttachmentFailed(a, id, msg):
            if let i = threads[a]?.draftAttachments.firstIndex(where: { $0.id == id }) {
                threads[a]?.draftAttachments[i].error = msg
            }
        case let .draftAttachmentRetrying(a, id):
            if let i = threads[a]?.draftAttachments.firstIndex(where: { $0.id == id }) {
                threads[a]?.draftAttachments[i].error = nil
            }
        case let .draftAttachmentsCleared(a, ids):
            threads[a]?.draftAttachments.removeAll { ids.contains($0.id) }
        case let .replyTo(a, id):
            threads[a, default: ThreadState()].replyTo = id
        case let .sending(a, on):
            threads[a, default: ThreadState()].sending = on
        case .sent(let m):
            var t = thread(m.thread)
            t.draft = ""
            t.replyTo = nil
            t.sending = false
            t.lastSentMessageID = m.id
            threads[m.thread] = t
            upsert(m)

        case .attachOpen(let a):
            attach = AttachState(presented: true, agent: a)
        case .attachClose:
            attach = AttachState()
        case .attachAdded(let p):
            attach.pending.append(p)
        case .attachRemoved(let id):
            attach.pending.removeAll { $0.id == id }
        case let .attachUploaded(id, f):
            if let i = attach.pending.firstIndex(where: { $0.id == id }) { attach.pending[i].file = f }
        case let .attachFailed(id, msg):
            if let i = attach.pending.firstIndex(where: { $0.id == id }) { attach.pending[i].error = msg }
        case .attachNote(let n):
            attach.note = n
        case .attachSending(let on):
            attach.sending = on

        case .driveStart(let a):
            drive = DriveState(active: true, agent: a, shortAnswers: drive.shortAnswers, phase: .listening)
        case .driveTranscript(let presented):
            drive.transcriptPresented = presented
            if presented { drive.agentPickerPresented = false }
        case .driveAgentPicker(let presented):
            drive.agentPickerPresented = presented
            if presented { drive.transcriptPresented = false }
        case .driveExit:
            drive = DriveState(shortAnswers: drive.shortAnswers)
        case .driveAgent(let a):
            drive.transcriptPresented = false
            drive.agentPickerPresented = false
            drive.agent = a
            drive.lastQuestion = nil
            drive.lastAnswer = nil
            drive.detailsSaved = false
        case .driveMuted(let m):
            drive.muted = m
            if m, drive.phase == .listening { drive.heard = "" }
        case .driveShortAnswers(let on):
            drive.shortAnswers = on
        case .drivePhase(let p):
            drive.phase = p
            if p != .listening { drive.heard = "" }
        case .driveHeard(let h):
            drive.heard = h
        case let .driveAsked(q, after):
            drive.lastQuestion = q
            drive.lastAnswer = nil
            drive.detailsSaved = false
            drive.askedAfter = after
            drive.heard = ""
            drive.phase = .thinking
        case let .driveAnswered(a, details):
            drive.lastAnswer = a
            drive.detailsSaved = details
            drive.phase = .speaking
            drive.heard = ""
        case let .driveRealtimeMode(on, sessionID):
            drive.liveRealtime = on
            drive.realtimeSessionID = sessionID
            if on { drive.error = nil }
        case let .driveRealtimeTranscriptDelta(role, delta):
            if role == "user" {
                drive.heard += delta
            } else if role == "assistant" {
                drive.lastAnswer = (drive.lastAnswer ?? "") + delta
                drive.heard = ""
            }
        case let .driveRealtimeTranscriptDone(role, text):
            if role == "user" {
                drive.lastQuestion = text
                drive.lastAnswer = nil
                drive.heard = ""
            } else if role == "assistant" {
                drive.lastAnswer = text
                drive.heard = ""
            }
        case .driveClearPendingReply:
            drive.lastQuestion = nil
            drive.heard = ""
        case .driveError(let e):
            drive.error = e

        case .toast(let t):
            toast = t
        case .copied(let id):
            copiedBlock = id
        case .banner(let b):
            banner = b
        case let .notifications(status, error):
            notifications = status
            notificationError = status == .failed ? error : nil
        }
    }

    private mutating func applyEvent(_ e: ServerEvent) {
        switch e.type {
        case "read":
            if let a = e.thread, let read = e.read { applyRead(a, read) }
        case "message", "job":
            guard let m = e.message else { return }
            upsert(m)
        case "delta":
            guard let id = e.id, let a = e.thread else { return }
            threads[a, default: ThreadState()].streaming[id] = e.text ?? ""
        case "agent":
            guard let a = e.agent, let st = e.state else { return }
            setState(a, st)
        case "agent_prefs":
            if let a = e.agent, let ignored = e.parentIgnored,
               let i = agents.firstIndex(where: { $0.name == a }) {
                agents[i].parentIgnored = ignored
            }
        case "runs":
            if let runs = e.runs { activeRuns = runs }
        default:
            break
        }
    }

    private mutating func upsert(_ m: AppMessage) {
        if !m.isScheduledJob {
            var t = thread(m.thread)
            if t.loading {
                if let i = t.pendingMessages.firstIndex(where: { $0.id == m.id }) {
                    t.pendingMessages[i] = m
                } else {
                    t.pendingMessages.append(m)
                }
            }
            if let i = t.messages.firstIndex(where: { $0.id == m.id }) {
                t.messages[i] = m
            } else if t.loaded || !t.messages.isEmpty {
                // Unloaded threads fetch full history when opened.
                let i = t.messages.firstIndex(where: { $0.id > m.id }) ?? t.messages.endIndex
                t.messages.insert(m, at: i)
            }
            if m.status != .streaming { t.streaming[m.id] = nil }
            threads[m.thread] = t
            noteLast(m)
        }
        if m.job != nil, m.role != .user, let i = jobs.firstIndex(where: { $0.name == m.job }) {
            if m.id >= jobs[i].lastRun.id {
                if m.id > jobs[i].lastRun.id { jobs[i].runs += 1 }
                jobs[i].lastRun = m
            }
            if var runs = jobRuns[m.job!] {
                if let k = runs.firstIndex(where: { $0.id == m.id }) { runs[k] = m } else { runs.insert(m, at: 0) }
                jobRuns[m.job!] = runs
            }
        }
    }

    /// Updates the inbox row for a message's thread if it is the newest.
    private mutating func noteLast(_ m: AppMessage) {
        if let i = agents.firstIndex(where: { $0.name == m.thread }) {
            if (agents[i].lastMessage?.id ?? 0) <= m.id {
                agents[i].lastMessage = m
                agents[i].needsYou = !m.pendingActions.isEmpty
            }
        }
    }

    private mutating func applyRead(_ agent: String, _ read: ReadState) {
        if let i = agents.firstIndex(where: { $0.name == agent }), read.lastReadId >= (agents[i].lastReadId ?? 0) {
            agents[i].lastReadId = read.lastReadId
            agents[i].unreadCount = read.unreadCount
        }
    }

    private mutating func setState(_ a: String, _ st: AgentState) {
        if let i = agents.firstIndex(where: { $0.name == a }) {
            agents[i].state = st
        }
    }
}

extension AppMessage {
    /// The part of a drive-mode reply meant to be spoken: everything before
    /// a line containing only "---".
    var spokenPart: (spoken: String, hasDetails: Bool) {
        let lines = text.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            let spoken = lines[..<i].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = lines[(i + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return (spoken, !rest.isEmpty)
        }
        return (text, false)
    }

    /// Returns the spoken prefix of a streaming reply once a complete "---"
    /// separator line (followed by a newline) has arrived, meaning the spoken
    /// summary is finalized and safe to prefetch for TTS.
    static func finalizedSpokenPrefix(in streamingText: String) -> String? {
        let lines = streamingText.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }),
              i + 1 < lines.count else { return nil }
        let spoken = lines[..<i].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return spoken.isEmpty ? nil : spoken
    }
}
