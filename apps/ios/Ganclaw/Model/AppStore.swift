import Foundation
import Observation

/// Owns AppState and runs side effects. Views call `send` for pure state
/// changes and the intent methods below for anything that does I/O.
@MainActor
@Observable
final class AppStore {
    private(set) var state = AppState()

    @ObservationIgnored private var client: APIClient?
    @ObservationIgnored private let events = EventStream()
    /// Every device access goes through here (Platform/).
    @ObservationIgnored let platform: Platform
    @ObservationIgnored private var threadLoadGeneration: [String: Int] = [:]
    @ObservationIgnored private var runsEventGeneration = 0
    @ObservationIgnored private var parentPrefsGeneration: [String: Int] = [:]
    @ObservationIgnored private var attachmentData: [String: Data] = [:]
    @ObservationIgnored private var draftAttachmentData: [String: Data] = [:]
    @ObservationIgnored private var draftUploadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private(set) var attachmentSession = UUID()
    private(set) var pendingDropLoads = 0
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Every action applied, newest last; the control server exposes it.
    @ObservationIgnored private(set) var actionLog: [String] = []
    /// Background results waiting to be read out in drive mode.
    @ObservationIgnored private var announcements: [Announcement] = []
    private struct Announcement { var thread: String; var id: Int64; var text: String }
    @ObservationIgnored private var announced: Set<Int64> = []
    @ObservationIgnored private var notifiedMessageIDs: Set<Int64> = []
    @ObservationIgnored private var ttsTask: Task<Void, Never>?
    private struct PrefetchedTTS {
        let thread: String
        let messageID: Int64
        let text: String
        let task: Task<Data, Error>
    }
    @ObservationIgnored private var prefetchedTTS: PrefetchedTTS?
    @ObservationIgnored private var speechGeneration = 0
    @ObservationIgnored private var ttsQuotaBackoffUntil: Date?
    /// Overridable in tests to drive server TTS synthesis deterministically.
    @ObservationIgnored var synthesizeTTS: ((String) async throws -> Data)?
    /// Overridable in tests to observe session pre-warm requests deterministically.
    @ObservationIgnored var warmThread: ((String, Bool) async -> Void)?
    /// Overridable in tests to drive WebRTC realtime session signaling deterministically.
    @ObservationIgnored var startRealtimeSession: ((String, String, Bool) async throws -> RealtimeStartResponse)?
    @ObservationIgnored var stopRealtimeSession: ((String, String?) async -> Void)?
    @ObservationIgnored private var realtimeGeneration = 0
    /// Overridable in tests to inject a custom URLSession-backed APIClient.
    @ObservationIgnored var makeClient: (URL, String) -> APIClient = { APIClient(baseURL: $0, token: $1) }

    init(platform: Platform) {
        self.platform = platform
        send(.speechPreferences(platform.speech.loadPreferences()))
        send(.predictiveText(platform.device.loadPredictiveText()))
        events.onEvent = { [weak self] e in self?.handle(event: e) }
        events.onStatus = { [weak self] s in self?.handle(status: s) }
        if let credentials = platform.keychain.load() { connect(credentials) }
        platform.notifications.observe({ [weak self] token in
            guard let self, let client = self.client else { return }
            Task {
                do {
                    try await client.registerPush(token)
                    self.send(.notifications(.on))
                } catch {
                    self.send(.notifications(.failed, error: "The server didn't accept this phone's registration. Check your connection and try again."))
                }
            }
        }, { [weak self] target in
            guard let self else { return }
            Task { await self.openNotification(target) }
        }, { [weak self] message in self?.send(.notifications(.failed, error: message)) })
    }

    func send(_ action: AppState.Action) {
        switch action {
        case .attachOpen, .attachClose:
            attachmentSession = UUID()
            pendingDropLoads = 0
        default: break
        }
        let oldUnread = state.totalUnread
        state.apply(action)
        if state.totalUnread != oldUnread {
            let count = state.totalUnread
            Task { await platform.notifications.setBadge(count) }
        }
        actionLog.append(String(describing: action).prefix(200).description)
        if actionLog.count > 500 { actionLog.removeFirst(actionLog.count - 500) }
    }

    var api: APIClient? { client }

    func setSpeechPreferences(_ preferences: SpeechPreferences) {
        if preferences.useServerTTS != state.speechPreferences.useServerTTS {
            ttsQuotaBackoffUntil = nil
            if !preferences.useServerTTS {
                cancelPrefetchedTTS()
            }
        }
        send(.speechPreferences(preferences))
        platform.speech.savePreferences(preferences)
    }

    func setPredictiveText(_ enabled: Bool) {
        send(.predictiveText(enabled))
        platform.device.savePredictiveText(enabled)
    }

    private func cancelPrefetchedTTS() {
        prefetchedTTS?.task.cancel()
        prefetchedTTS = nil
    }

    func stopSpeaking() {
        speechGeneration += 1
        ttsTask?.cancel()
        ttsTask = nil
        cancelPrefetchedTTS()
        platform.speech.stopSpeaking()
    }

    func previewVoice() {
        ttsQuotaBackoffUntil = nil
        speak("Hello. This is how your agent replies will sound.") {}
    }

    /// Selects an on-device voice ("" for the system default) and plays it.
    func chooseVoice(_ id: String) {
        var value = state.speechPreferences
        value.voiceID = id
        setSpeechPreferences(value)
        speak("Hello. This is how your agent replies will sound.", preferServerTTS: false) {}
    }

    private func shouldUseServerTTS(preferServerTTS: Bool) -> Bool {
        guard preferServerTTS,
              state.serverTTSAvailable,
              state.speechPreferences.useServerTTS,
              synthesizeTTS != nil || client != nil else { return false }
        if let until = ttsQuotaBackoffUntil, Date() < until { return false }
        return true
    }

    private func ttsFetcher() -> ((String) async throws -> Data)? {
        if let custom = synthesizeTTS { return custom }
        if let client { return { try await client.synthesizeSpeech(text: $0) } }
        return nil
    }

    private func prefetchDriveTTS(id: Int64, thread: String, text: String) {
        if text.isEmpty {
            if prefetchedTTS?.thread == thread, prefetchedTTS?.messageID == id {
                cancelPrefetchedTTS()
            }
            return
        }
        let d = state.drive
        guard d.active, thread == d.agent, id > d.askedAfter, d.lastQuestion != nil, d.lastAnswer == nil,
              shouldUseServerTTS(preferServerTTS: true),
              let fetcher = ttsFetcher() else { return }
        let existing = state.thread(thread).message(id)
            ?? (state.agent(thread)?.lastMessage?.id == id ? state.agent(thread)?.lastMessage : nil)
        if let existing, !(existing.job ?? "").isEmpty {
            return
        }
        guard let spoken = AppMessage.finalizedSpokenPrefix(in: text) else {
            if prefetchedTTS?.thread == thread, prefetchedTTS?.messageID == id {
                cancelPrefetchedTTS()
            }
            return
        }
        if let current = prefetchedTTS,
           current.thread == thread,
           current.messageID == id,
           current.text == spoken {
            return
        }
        cancelPrefetchedTTS()
        let task = Task { try await fetcher(spoken) }
        prefetchedTTS = PrefetchedTTS(thread: thread, messageID: id, text: spoken, task: task)
    }

    private func speak(_ text: String, thread: String? = nil, messageID: Int64? = nil, preferServerTTS: Bool = true, done: @escaping () -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            done()
            return
        }
        speechGeneration += 1
        let gen = speechGeneration
        ttsTask?.cancel()
        ttsTask = nil

        guard shouldUseServerTTS(preferServerTTS: preferServerTTS) else {
            cancelPrefetchedTTS()
            platform.speech.speak(trimmed) { [weak self] in
                guard let self, self.speechGeneration == gen else { return }
                done()
            }
            return
        }

        let prefetched: Task<Data, Error>?
        if let thread, let messageID,
           let candidate = prefetchedTTS,
           candidate.thread == thread,
           candidate.messageID == messageID,
           candidate.text == trimmed {
            prefetched = candidate.task
            prefetchedTTS = nil
        } else {
            prefetched = nil
            cancelPrefetchedTTS()
        }

        // Stop any earlier speech immediately while fetching the new clip.
        platform.speech.stopSpeaking()

        let fetcher = ttsFetcher()
        if prefetched == nil, fetcher == nil {
            platform.speech.speak(trimmed) { [weak self] in
                guard let self, self.speechGeneration == gen else { return }
                done()
            }
            return
        }

        ttsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audio: Data
                if let prefetched {
                    audio = try await withTaskCancellationHandler {
                        try await prefetched.value
                    } onCancel: {
                        prefetched.cancel()
                    }
                } else {
                    audio = try await fetcher!(trimmed)
                }
                guard !Task.isCancelled, self.speechGeneration == gen else { return }
                self.ttsTask = nil
                self.platform.speech.playAudio(audio) { [weak self] succeeded in
                    guard let self, self.speechGeneration == gen else { return }
                    if succeeded {
                        done()
                    } else {
                        self.platform.speech.speak(trimmed) { [weak self] in
                            guard let self, self.speechGeneration == gen else { return }
                            done()
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, self.speechGeneration == gen else { return }
                self.ttsTask = nil
                if let apiError = error as? APIError {
                    if apiError.code == "tts_quota_exceeded" {
                        self.ttsQuotaBackoffUntil = Date().addingTimeInterval(600)
                    } else if apiError.code == "tts_disabled" {
                        self.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: false)))
                    }
                }
                self.platform.speech.speak(trimmed) { [weak self] in
                    guard let self, self.speechGeneration == gen else { return }
                    done()
                }
            }
        }
    }

    // MARK: Pairing

    func pair() async {
        let p = state.pairing
        var serverText = p.server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !serverText.contains("://") { serverText = "https://" + serverText }
        guard let server = URL(string: serverText), server.host != nil else {
            send(.pairFailed("Enter the server address, e.g. https://ganclaw.example.com"))
            return
        }
        let code = p.code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            send(.pairFailed("Enter the code from `ganclaw app pair`."))
            return
        }
        send(.pairStarted)
        let name = platform.device.name()
        do {
            let r = try await APIClient(baseURL: server).pair(code: code, deviceName: name)
            let creds = Credentials(server: server, token: r.token, deviceName: r.device.name)
            platform.keychain.save(creds)
            connect(creds)
        } catch {
            send(.pairFailed(describe(error)))
        }
    }

    func open(link: PairLink) async {
        send(.pairFields(server: link.server.absoluteString, code: link.code))
        if state.connection == .unpaired { await pair() }
    }

    func connect(_ c: Credentials) {
        client = makeClient(c.server, c.token)
        send(.paired(server: c.server, deviceName: c.deviceName))
        events.connect(client!)
        // Loading agents never waits on notification setup.
        Task {
            if let commands = try? await client?.commands(), self.client?.baseURL == c.server, self.client?.token == c.token {
                send(.commandsLoaded(commands))
            }
        }
        Task {
            if let me = try? await client?.me(), self.client?.baseURL == c.server, self.client?.token == c.token {
                send(.serverCapabilitiesLoaded(me.capabilities ?? ServerCapabilities()))
            }
        }
        Task { await syncNotifications() }
        Task { await refresh() }
    }

    func unpair(reason: String? = nil) {
        if reason == nil, let client {
            // Tell the server first so it stops notifying this phone, but
            // never trap the user in a pairing with a server that's gone.
            Task {
                do {
                    try await client.unpair()
                    self.unpair(reason: "")
                } catch {
                    self.unpair(reason: "Unpaired this phone, but the server couldn't be reached. It may keep sending notifications until you run `ganclaw app unpair` there.")
                }
            }
            return
        }
        events.disconnect()
        platform.speech.stopListening()
        stopSpeaking()
        ttsQuotaBackoffUntil = nil
        client = nil
        platform.keychain.clear()
        attachmentData = [:]
        for task in draftUploadTasks.values { task.cancel() }
        draftUploadTasks = [:]
        draftAttachmentData = [:]
        parentPrefsGeneration = [:]
        notifiedMessageIDs = []
        send(.unpaired(reason: reason == "" ? nil : reason))
    }

    /// Asks the OS for notification permission. On iOS, the APNs token callback
    /// in `init` flips state to `.on` once the server saves it; on macOS,
    /// authorization immediately enables local notifications and badges.
    func enableNotifications() async {
        guard client != nil else { return }
        send(.notifications(.enabling))
        do {
            try await platform.notifications.enable()
            if !platform.notifications.usesRemotePush {
                send(.notifications(.on))
                await platform.notifications.setBadge(state.totalUnread)
            }
        }
        catch PlatformError.denied { send(.notifications(.denied)) }
        catch { send(.notifications(.failed, error: describe(error))) }
    }

    func openNotificationSettings() { platform.notifications.openSystemSettings() }

    /// Sends a local test notification on platforms that deliver local alerts.
    func sendTestNotification() async {
        guard !platform.notifications.usesRemotePush else { return }
        let target = state.path.last.flatMap { route -> String? in
            if case .thread(let a) = route { return a }
            return nil
        } ?? state.sortedAgents.first?.name ?? ""
        await platform.notifications.post(LocalNotification(
            id: "test-\(UUID().uuidString)",
            title: "Ganclaw",
            body: "Desktop notifications are working.",
            thread: target,
            job: nil
        ))
    }

    /// Runs on connect and every activation, so the setting reflects changes
    /// made in system Settings and (on iOS) the server always has the current token.
    func syncNotifications(promptIfNotDetermined: Bool = false) async {
        guard let client else { return }
        if await platform.notifications.registerIfAuthorized() {
            if !platform.notifications.usesRemotePush {
                send(.notifications(.on))
                await platform.notifications.setBadge(state.totalUnread)
            } else if state.notifications != .on {
                // Keep showing "on" while the refreshed token is sent.
                send(.notifications(.enabling))
            }
        } else {
            let denied = await platform.notifications.isDenied()
            // An enable in progress (prompt up, token on its way) isn't "off":
            // don't overwrite it, or remove the token it's about to register.
            if !denied && state.notifications == .enabling { return }
            if !denied && promptIfNotDetermined && !platform.notifications.usesRemotePush {
                await enableNotifications()
                return
            }
            send(.notifications(denied ? .denied : .off))
            if platform.notifications.usesRemotePush {
                try? await client.removePush()
            }
        }
    }

    // MARK: Loading

    /// Checks whether the live event stream is still responsive (e.g. on wake)
    /// without firing a duplicate HTTP refresh while the network may still be settling.
    func verifyEventStream() {
        guard client != nil else { return }
        events.verifyConnection()
    }

    func refresh() async {
        guard let client else { return }
        events.verifyConnection()
        let runsGen = runsEventGeneration
        let prefsGen = parentPrefsGeneration
        do {
            async let agents = client.agents()
            async let jobs = client.jobs()
            async let runs = client.activeRuns()
            async let me = client.me()
            let (a, j) = try await (agents, jobs)
            let r = try? await runs
            let m = try? await me
            guard self.client?.baseURL == client.baseURL, self.client?.token == client.token else { return }
            let mergedAgents = a.map { incoming in
                var value = incoming
                // Preserve a newer live parent_ignored toggle/event that landed while GET /agents was in flight.
                if value.isReport,
                   parentPrefsGeneration[value.name] != prefsGen[value.name],
                   let previous = state.agent(value.name) {
                    value.parentIgnored = previous.parentIgnored
                }
                return value
            }
            send(.agentsLoaded(mergedAgents))
            send(.jobsLoaded(j))
            // Don't let a slower HTTP snapshot overwrite a newer WebSocket runs event.
            if let r, runsEventGeneration == runsGen { send(.activeRunsLoaded(r)) }
            if let m { send(.serverCapabilitiesLoaded(m.capabilities ?? ServerCapabilities())) }
            send(.banner(nil))
            await platform.notifications.setBadge(state.totalUnread)
            guard self.client?.baseURL == client.baseURL, self.client?.token == client.token else { return }
            for case .thread(let name) in state.path { await loadThread(name) }
        } catch {
            guard self.client?.baseURL == client.baseURL, self.client?.token == client.token else { return }
            fail(error)
        }
    }

    func loadThread(_ agent: String) async {
        guard let client else { return }
        let generation = (threadLoadGeneration[agent] ?? 0) + 1
        threadLoadGeneration[agent] = generation
        send(.threadLoading(agent))
        do {
            // A view's task can be cancelled when the user navigates away.
            // Keep the request alive so it can still populate the thread and
            // does not invalidate another overlapping load with no replacement.
            let request = Task { try await client.messages(agent: agent) }
            let page = try await request.value
            guard threadLoadGeneration[agent] == generation else { return }
            let wasWorking = state.agent(agent)?.state.working ?? false
            send(.threadLoaded(agent, page.messages, page.state))
            if wasWorking && !page.state.working {
                // Local state thought this thread was still working, so the
                // live stream likely missed its completion. Probe the socket
                // and reconcile active runs so the Running badge clears too.
                events.verifyConnection()
                let runsGen = runsEventGeneration
                Task {
                    if let runs = try? await client.activeRuns(),
                       self.client?.baseURL == client.baseURL,
                       self.client?.token == client.token,
                       self.runsEventGeneration == runsGen {
                        self.send(.activeRunsLoaded(runs))
                    }
                }
            }
        } catch {
            guard threadLoadGeneration[agent] == generation else { return }
            send(.threadFailed(agent, describe(error)))
            fail(error, quiet: true)
        }
    }

    func loadJobRuns(_ job: String) async {
        guard let client else { return }
        do {
            send(.jobRunsLoaded(job, try await client.jobRuns(job: job)))
        } catch {
            fail(error)
        }
    }

    /// Marks a thread read through `id`. Views call it when the user is
    /// looking at the conversation (bottom visible, typing, scrolling); drive
    /// mode calls it with `heard: true` for a reply it read aloud, since the
    /// thread isn't on screen then.
    func markRead(_ agent: String, through id: Int64, heard: Bool = false) async {
        guard let client, id > (state.agent(agent)?.lastReadId ?? 0),
              heard || state.currentScreen == "thread:\(agent)" else { return }
        do {
            let read = try await client.markRead(agent: agent, messageID: id)
            send(.readState(agent, read))
            if read.unreadCount == 0 {
                await platform.notifications.clearThread(agent)
            }
        }
        catch { fail(error, quiet: true) }
    }

    // MARK: Navigation

    @discardableResult
    func openNotification(_ target: String) async -> Bool {
        guard client != nil else { return false }
        await refresh()
        if target.hasPrefix("job:") {
            let job = String(target.dropFirst(4))
            if state.jobs.contains(where: { $0.name == job }) {
                #if os(macOS)
                select(.job(job))
                #else
                openJob(job)
                #endif
                return true
            }
        }
        guard state.agents.contains(where: { $0.name == target }) else { return false }
        openThread(target)
        return true
    }

    func openThread(_ agent: String) {
        #if os(macOS)
        if state.path != [.thread(agent)] { send(.setPath([.thread(agent)])) }
        #else
        if state.path.last != .thread(agent) { send(.push(.thread(agent))) }
        #endif
        Task { await loadThread(agent) }
    }

    func openJob(_ job: String) {
        send(.push(.job(job)))
        Task { await loadJobRuns(job) }
    }

    /// "Ask about this run": open the job's agent thread replying to it.
    func ask(about run: AppMessage) {
        send(.setPath([.thread(run.thread)]))
        send(.replyTo(run.thread, run.id))
        Task { await loadThread(run.thread) }
    }

    // MARK: Messages

    func sendDraft(_ agent: String, voice: Bool = false) async {
        let t = state.thread(agent)
        guard t.canSend else { return }
        let text = t.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentIDs = t.draftAttachments.map(\.id)
        let fileIDs = t.draftAttachments.compactMap { $0.file?.id }
        guard await sendMessage(agent, text: text, fileIDs: fileIDs, replyTo: t.replyTo, voice: voice) != nil else { return }
        if !attachmentIDs.isEmpty {
            for id in attachmentIDs {
                draftUploadTasks.removeValue(forKey: id)?.cancel()
                draftAttachmentData.removeValue(forKey: id)
            }
            send(.draftAttachmentsCleared(agent, Set(attachmentIDs)))
        }
    }

    @discardableResult
    func sendMessage(_ agent: String, text: String, fileIDs: [String], replyTo: Int64?, voice: Bool, driveMode: Bool = false) async -> AppMessage? {
        guard let client else { return nil }
        send(.sending(agent, true))
        do {
            let m = try await client.send(agent: agent, text: text, fileIDs: fileIDs, replyTo: replyTo, voice: voice, driveMode: driveMode)
            send(.sent(m))
            events.verifyConnection()
            return m
        } catch {
            send(.sending(agent, false))
            fail(error)
            return nil
        }
    }

    /// Taps a reply button: answers that message with the label.
    func choose(_ label: String, on message: AppMessage) async {
        await sendMessage(message.thread, text: label, fileIDs: [], replyTo: message.id, voice: false)
    }

    func stop(_ agent: String) async {
        do { try await client?.stop(agent: agent) } catch { fail(error) }
    }

    func reset(_ agent: String) async {
        do { try await client?.reset(agent: agent) } catch { fail(error) }
    }

    func setParentIgnored(_ agent: String, ignored: Bool) async {
        guard let client else { return }
        do {
            let saved = try await client.setParentIgnored(agent: agent, ignored: ignored)
            parentPrefsGeneration[agent, default: 0] += 1
            send(.agentParentIgnored(agent, saved))
        } catch {
            fail(error)
        }
    }

    // MARK: Inline composer attachments

    func draftAttachmentData(for id: String) -> Data? { draftAttachmentData[id] }

    func addDraftAttachment(agent: String, name: String, mime: String, data: Data) {
        guard client != nil else { return }
        let id = UUID().uuidString
        draftAttachmentData[id] = data
        send(.draftAttachmentAdded(agent, PendingAttachment(id: id, name: name, mime: mime, size: Int64(data.count))))
        startDraftUpload(agent: agent, id: id, name: name, mime: mime, data: data)
    }

    func retryDraftAttachment(agent: String, id: String) {
        guard let item = state.thread(agent).draftAttachments.first(where: { $0.id == id }),
              item.error != nil,
              let data = draftAttachmentData[id] else { return }
        send(.draftAttachmentRetrying(agent, id))
        startDraftUpload(agent: agent, id: id, name: item.name, mime: item.mime, data: data)
    }

    func removeDraftAttachment(_ agent: String, id: String) {
        draftUploadTasks.removeValue(forKey: id)?.cancel()
        draftAttachmentData.removeValue(forKey: id)
        send(.draftAttachmentRemoved(agent, id))
    }

    private func startDraftUpload(agent: String, id: String, name: String, mime: String, data: Data) {
        guard let client else { return }
        draftUploadTasks[id]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let file = try await client.upload(agent: agent, name: name, mime: mime, data: data)
                guard !Task.isCancelled,
                      self.client?.baseURL == client.baseURL,
                      self.client?.token == client.token,
                      self.state.thread(agent).draftAttachments.contains(where: { $0.id == id }) else { return }
                self.draftUploadTasks.removeValue(forKey: id)
                self.send(.draftAttachmentUploaded(agent, id, file))
            } catch {
                guard !Task.isCancelled,
                      self.client?.baseURL == client.baseURL,
                      self.client?.token == client.token,
                      self.state.thread(agent).draftAttachments.contains(where: { $0.id == id }) else { return }
                self.draftUploadTasks.removeValue(forKey: id)
                self.send(.draftAttachmentFailed(agent, id, self.describe(error)))
                self.fail(error)
            }
        }
        draftUploadTasks[id] = task
    }

    // MARK: Attachments

    func beginDropLoads(_ count: Int) { pendingDropLoads += count }
    func finishDropLoad() { pendingDropLoads = max(0, pendingDropLoads - 1) }

    func addAttachment(name: String, mime: String, data: Data) {
        guard let agent = state.attach.agent, let client else { return }
        let id = UUID().uuidString
        attachmentData[id] = data
        send(.attachAdded(PendingAttachment(id: id, name: name, mime: mime, size: Int64(data.count))))
        Task {
            do {
                let f = try await client.upload(agent: agent, name: name, mime: mime, data: data)
                send(.attachUploaded(id, f))
            } catch {
                send(.attachFailed(id, describe(error)))
            }
            attachmentData[id] = nil
        }
    }

    func removeAttachment(_ id: String) {
        attachmentData[id] = nil
        send(.attachRemoved(id))
    }

    func sendAttachments() async {
        let a = state.attach
        guard let agent = a.agent, a.ready, !a.sending, pendingDropLoads == 0 else { return }
        send(.attachSending(true))
        let ids = a.pending.compactMap { $0.file?.id }
        let note = a.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = await sendMessage(agent, text: note, fileIDs: ids, replyTo: state.thread(agent).replyTo, voice: false) != nil
        send(.attachSending(false))
        if ok { send(.attachClose) }
    }

    // MARK: Copy blocks

    func copy(_ text: String, block: String, label: String) {
        platform.pasteboard.setString(text)
        send(.copied(block))
        showToast("\(label) copied")
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if state.copiedBlock == block { send(.copied(nil)) }
        }
    }

    func showToast(_ text: String) {
        toastTask?.cancel()
        send(.toast(text))
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled { send(.toast(nil)) }
        }
    }

    // MARK: Drive mode

    func startDrive(_ agent: String?) async {
        guard let agent = agent ?? state.sortedAgents.first?.name else { return }
        stopSpeaking()
        stopActiveRealtime(notifyServer: true)
        send(.driveStart(agent))
        if state.serverRealtimeAvailable || startRealtimeSession != nil {
            let startedLive = await startRealtimeDrive(agent)
            if startedLive {
                if state.drive.active { Task { await loadThread(agent) } }
                return
            }
            guard state.drive.active, state.drive.agent == agent else { return }
        }
        await startClassicDrive(agent)
    }

    private func startClassicDrive(_ agent: String) async {
        warmDriveAgent(agent)
        do {
            try await platform.speech.requestAccess()
            guard state.drive.active, state.drive.agent == agent, !state.drive.liveRealtime else { return }
            if !state.drive.muted { try listen() }
            platform.device.setIdleTimerDisabled(true)
        } catch {
            guard state.drive.active, state.drive.agent == agent else { return }
            send(.driveError(describe(error)))
        }
        if state.drive.active {
            Task { await loadThread(agent) }
        }
    }

    private func startRealtimeDrive(_ agent: String) async -> Bool {
        guard state.drive.active, state.drive.agent == agent else { return false }
        platform.speech.stopListening()
        stopSpeaking()
        platform.speech.relinquishAudioSession()
        realtimeGeneration += 1
        let gen = realtimeGeneration
        send(.driveRealtimeMode(true, sessionID: nil))
        send(.drivePhase(.thinking))
        do {
            try await platform.realtime.requestAccess()
            guard state.drive.active, state.drive.agent == agent, realtimeGeneration == gen else {
                if realtimeGeneration == gen { stopActiveRealtime(notifyServer: false) }
                return false
            }
            let short = state.drive.shortAnswers
            try await platform.realtime.start({ [weak self] offerSDP in
                guard let self, self.realtimeGeneration == gen else { throw RealtimeError.cancelled }
                let resp: RealtimeStartResponse
                if let custom = self.startRealtimeSession {
                    resp = try await custom(agent, offerSDP, short)
                } else if let client = self.client {
                    resp = try await client.startRealtime(agent: agent, sdp: offerSDP, shortAnswers: short)
                } else {
                    throw APIError(status: 0, code: "offline", message: "Not connected to server.")
                }
                guard self.realtimeGeneration == gen else {
                    self.notifyServerStopRealtime(agent: agent, sessionID: resp.sessionId)
                    throw RealtimeError.cancelled
                }
                self.send(.driveRealtimeMode(true, sessionID: resp.sessionId))
                return resp.sdp
            }, { [weak self] phase in
                guard let self, self.state.drive.active, self.state.drive.liveRealtime, self.realtimeGeneration == gen else { return }
                switch phase {
                case .connecting:
                    self.send(.drivePhase(.thinking))
                case .listening:
                    self.send(.drivePhase(.listening))
                case .thinking:
                    self.send(.drivePhase(.thinking))
                case .speaking:
                    self.send(.drivePhase(.speaking))
                case .disconnected(let reason):
                    self.handleRealtimeDropped(agent: agent, reason: reason, notifyServer: true)
                }
            })
            guard state.drive.active, state.drive.agent == agent, realtimeGeneration == gen else {
                if realtimeGeneration == gen { stopActiveRealtime(notifyServer: true) }
                return false
            }
            platform.realtime.setMuted(state.drive.muted)
            platform.device.setIdleTimerDisabled(true)
            send(.drivePhase(.listening))
            return true
        } catch {
            if realtimeGeneration == gen {
                stopActiveRealtime(notifyServer: true)
            }
            return false
        }
    }

    private func handleRealtimeDropped(agent: String, reason: String?, notifyServer: Bool) {
        stopActiveRealtime(notifyServer: notifyServer)
        // Clear any pending realtime question so classic speakIfDriveReply does
        // not double-speak a transcript that was already partially spoken live.
        send(.driveClearPendingReply)
        guard state.drive.active, state.drive.agent == agent else { return }
        if let reason, !reason.isEmpty {
            send(.driveError(reason))
        }
        Task { await startClassicDrive(agent) }
    }

    private func stopActiveRealtime(notifyServer: Bool) {
        realtimeGeneration += 1
        let prevAgent = state.drive.agent
        let prevSession = state.drive.realtimeSessionID
        let wasLive = state.drive.liveRealtime
        if wasLive {
            platform.realtime.stop()
            send(.driveRealtimeMode(false, sessionID: nil))
            // Only notify the server when we actually received a session ID so a
            // failed start never stops another device's call on the same agent.
            if notifyServer, let prevAgent, let prevSession, !prevSession.isEmpty {
                notifyServerStopRealtime(agent: prevAgent, sessionID: prevSession)
            }
        }
    }

    private func notifyServerStopRealtime(agent: String, sessionID: String?) {
        if let custom = stopRealtimeSession {
            Task { await custom(agent, sessionID) }
            return
        }
        guard let client else { return }
        Task { try? await client.stopRealtime(agent: agent, sessionID: sessionID) }
    }

    func selectDriveAgent(_ agent: String) {
        cancelPrefetchedTTS()
        let isActive = state.drive.active
        let shouldUseRealtime = isActive && (state.drive.liveRealtime || state.serverRealtimeAvailable || startRealtimeSession != nil)
        stopActiveRealtime(notifyServer: true)
        send(.driveAgent(agent))
        if shouldUseRealtime {
            platform.speech.stopListening()
            stopSpeaking()
            Task {
                let ok = await startRealtimeDrive(agent)
                if !ok, state.drive.active, state.drive.agent == agent {
                    await startClassicDrive(agent)
                }
            }
        } else if isActive {
            warmDriveAgent(agent)
        }
        Task { await loadThread(agent) }
    }

    func warmDriveAgent(_ agent: String) {
        if let custom = warmThread {
            Task { await custom(agent, true) }
            return
        }
        guard let client else { return }
        Task { try? await client.warm(agent: agent, driveMode: true) }
    }

    func exitDrive() {
        announcements = []
        stopActiveRealtime(notifyServer: true)
        platform.speech.stopListening()
        stopSpeaking()
        platform.device.setIdleTimerDisabled(false)
        send(.driveExit)
    }

    func setDriveMuted(_ muted: Bool) {
        send(.driveMuted(muted))
        if state.drive.liveRealtime {
            platform.realtime.setMuted(muted)
            return
        }
        if muted {
            platform.speech.stopListening()
        } else {
            do { try listen() } catch { send(.driveError(describe(error))) }
        }
    }

    func repeatLastAnswer() {
        guard state.drive.active, let a = state.drive.lastAnswer else { return }
        if state.drive.liveRealtime { return }
        send(.drivePhase(.speaking))
        speak(a) { [weak self] in self?.spokeReply() }
    }

    func stopDriveSpeaking() {
        if state.drive.liveRealtime {
            platform.realtime.interrupt()
            return
        }
        announcements = []
        stopSpeaking()
        if state.drive.active, state.drive.phase == .speaking {
            send(.drivePhase(.listening))
        }
    }

    private func listen() throws {
        try platform.speech.listen { [weak self] text, final in self?.heard(text, final: final) }
    }

    private func heard(_ text: String, final: Bool) {
        let d = state.drive
        guard d.active, !d.muted, d.phase != .speaking, ttsTask == nil, !platform.speech.isSpeaking(), let agent = d.agent else { return }
        if !final {
            if d.phase == .idle { send(.drivePhase(.listening)) }
            send(.driveHeard(text))
            return
        }
        let after = state.thread(agent).messages.last?.id ?? state.agent(agent)?.lastMessage?.id ?? 0
        cancelPrefetchedTTS()
        send(.driveAsked(text, after: after))
        Task {
            if await sendMessage(agent, text: text, fileIDs: [], replyTo: nil, voice: d.shortAnswers, driveMode: true) == nil {
                if state.drive.active, state.drive.phase == .thinking {
                    send(.drivePhase(.listening))
                }
            }
        }
    }

    private func spokeReply() {
        if state.drive.active, state.drive.phase == .speaking { send(.drivePhase(.listening)) }
        speakNextAnnouncement()
    }

    /// Speaks a finished reply in the drive thread. Job runs (scheduled
    /// reports, background work) aren't answers to the question.
    private func speakIfDriveReply(_ m: AppMessage) {
        let d = state.drive
        guard d.active, !d.liveRealtime, m.thread == d.agent, m.role != .user, m.status != .streaming, (m.job ?? "").isEmpty,
              m.id > d.askedAfter, d.lastQuestion != nil, d.lastAnswer == nil else { return }
        let (spoken, details) = m.spokenPart
        let answer = spoken.isEmpty ? "Done." : spoken
        send(.driveAnswered(answer, details: details || !m.files.isEmpty || !m.actions.isEmpty))
        speak(answer, thread: m.thread, messageID: m.id) { [weak self] in self?.spokeReply() }
        Task { await markRead(m.thread, through: m.id, heard: true) }
    }

    /// Reads out background work finishing in the drive thread, once the
    /// conversation is free (not while thinking about or speaking a reply).
    private func announceIfBackgroundResult(_ m: AppMessage) {
        let d = state.drive
        guard d.active, !d.liveRealtime, m.thread == d.agent, m.role != .user, m.status != .streaming,
              m.job == AppMessage.backgroundJob, announced.insert(m.id).inserted else { return }
        let spoken = m.spokenPart.spoken
        announcements.append(Announcement(thread: m.thread, id: m.id, text: spoken.isEmpty || spoken.count > 400
            ? "A background task finished. The details are in the thread." : spoken))
        speakNextAnnouncement()
    }

    private func speakNextAnnouncement() {
        guard state.drive.active, state.drive.phase == .listening, !announcements.isEmpty else { return }
        let next = announcements.removeFirst()
        send(.drivePhase(.speaking))
        speak(next.text) { [weak self] in self?.spokeReply() }
        Task { await markRead(next.thread, through: next.id, heard: true) }
    }

    // MARK: Events

    func handle(event e: ServerEvent) {
        if e.type == "hello" {
            // Catch up on anything missed while disconnected.
            Task { await refresh() }
            return
        }
        if e.type == "runs", e.runs != nil {
            runsEventGeneration += 1
        }
        if e.type == "agent_prefs", let agent = e.agent, e.parentIgnored != nil {
            parentPrefsGeneration[agent, default: 0] += 1
        }
        send(.event(e))
        if e.type == "read", let thread = e.thread, let read = e.read, read.unreadCount == 0 {
            Task { await platform.notifications.clearThread(thread) }
        }
        if e.type == "delta", let id = e.id, let thread = e.thread {
            prefetchDriveTTS(id: id, thread: thread, text: e.text ?? "")
        }
        if e.type == "realtime", let rt = e.realtime, e.thread == state.drive.agent,
           state.drive.active, state.drive.liveRealtime {
            handleRealtimeEvent(rt)
        }
        if (e.type == "message" || e.type == "job"), let m = e.message {
            notifyIfIncoming(m)
            if e.type == "message" {
                if state.drive.active, state.drive.liveRealtime, m.thread == state.drive.agent, m.role != .user {
                    Task { await markRead(m.thread, through: m.id, heard: true) }
                }
                speakIfDriveReply(m)
                announceIfBackgroundResult(m)
                if m.status != .streaming, prefetchedTTS?.thread == m.thread, prefetchedTTS?.messageID == m.id {
                    cancelPrefetchedTTS()
                }
            }
        }
    }

    private func handleRealtimeEvent(_ rt: RealtimeServerEvent) {
        // Ignore realtime events until this session has a confirmed ID and only
        // accept events belonging to that exact session.
        guard let activeID = state.drive.realtimeSessionID, !activeID.isEmpty,
              rt.sessionId == activeID else {
            return
        }
        switch rt.kind {
        case "transcript_delta":
            if let role = rt.role, let delta = rt.delta, !delta.isEmpty {
                send(.driveRealtimeTranscriptDelta(role: role, delta: delta))
            }
        case "transcript_done":
            if let role = rt.role, let text = rt.text, !text.isEmpty {
                send(.driveRealtimeTranscriptDone(role: role, text: text))
            }
        case "error":
            if let msg = rt.message, !msg.isEmpty {
                send(.driveError(msg))
            }
        case "closed":
            guard let agent = state.drive.agent else {
                stopActiveRealtime(notifyServer: false)
                return
            }
            let reason = (rt.reason != nil && !rt.reason!.isEmpty && rt.reason != "stopped by client")
                ? "Live voice ended: \(rt.reason!)"
                : nil
            handleRealtimeDropped(agent: agent, reason: reason, notifyServer: false)
        default:
            break
        }
    }

    private func notifyIfIncoming(_ m: AppMessage) {
        guard !platform.notifications.usesRemotePush,
              state.notifications == .on,
              !notifiedMessageIDs.contains(m.id) else { return }
        guard let note = LocalNotification.from(
            message: m,
            isAppActive: platform.notifications.isAppActive(),
            activeRoute: state.path.last,
            driveAgent: state.drive.active ? state.drive.agent : nil
        ) else { return }
        notifiedMessageIDs.insert(m.id)
        if notifiedMessageIDs.count > 500 {
            let cutoff = notifiedMessageIDs.sorted().dropLast(250)
            notifiedMessageIDs.subtract(cutoff)
        }
        Task { await platform.notifications.post(note) }
    }

    private func handle(status s: EventStream.Status) {
        switch s {
        case .connected: send(.connection(.connected))
        case .connecting: if state.connection != .connected { send(.connection(.connecting)) }
        case .disconnected: send(.connection(.disconnected))
        }
    }

    private func fail(_ error: Error, quiet: Bool = false) {
        if let e = error as? APIError, e.isUnauthorized {
            unpair(reason: "This phone was unpaired. Run `ganclaw app pair` for a new code.")
            return
        }
        if !quiet { send(.banner(describe(error))) }
    }

    func describe(_ error: Error) -> String {
        if let e = error as? APIError { return e.message }
        if let e = error as? URLError {
            switch e.code {
            case .notConnectedToInternet: return "You're offline."
            case .cannotConnectToHost, .cannotFindHost, .timedOut: return "Can't reach the ganclaw server."
            case .serverCertificateUntrusted, .secureConnectionFailed: return "The server's certificate isn't trusted."
            default: break
            }
        }
        return error.localizedDescription
    }
}
