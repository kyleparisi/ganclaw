import XCTest
@testable import Ganclaw

final class AppStateTests: XCTestCase {
    func testOpenItemsReplaceSeparateTaskFilterAndDecodeSharedRecords() throws {
        XCTAssertEqual(InboxFilter.needsYou.title, "Open items")
        XCTAssertEqual(InboxFilter.allCases, [.all, .running, .needsYou, .jobs])
        let item = try JSON.decoder.decode(OpenItem.self, from: Data(#"{"id":"item-1","title":"Review draft","state":"waiting","waiting_on":"alex","agent":"support","follow_up":"2026-12-01","version":2,"updated_at":"2026-11-04T00:00:00Z"}"#.utf8))
        XCTAssertEqual(item.waitingOn, "alex")
        XCTAssertEqual(item.followUp, "2026-12-01")
        XCTAssertEqual(item.version, 2)
        XCTAssertEqual(try JSON.decoder.decode(OpenItem.self, from: JSON.encoder.encode(item)), item)
    }

    private func msg(_ id: Int64, _ thread: String = "infra", role: Role = .agent, text: String = "hi",
                     status: MessageStatus = .done, actions: [String] = [], answer: String? = nil, job: String? = nil) -> AppMessage {
        AppMessage(id: id, thread: thread, role: role, text: text, files: [], actions: actions, answer: answer,
                   status: status, job: job, replyTo: nil, provider: nil,
                   createdAt: Date(timeIntervalSince1970: Double(id)), updatedAt: Date(timeIntervalSince1970: Double(id)))
    }

    private func agent(_ name: String, last: AppMessage? = nil, working: Bool = false, needsYou: Bool = false) -> AgentSummary {
        AgentSummary(name: name, state: AgentState(working: working, detail: nil, since: nil), lastMessage: last, needsYou: needsYou)
    }

    func testReadEventsUpdateSharedCountsWithoutMovingBackward() throws {
        var state = AppState()
        var summary = agent("support")
        summary.lastReadId = 10
        summary.unreadCount = 3
        state.apply(.agentsLoaded([summary]))
        XCTAssertEqual(state.totalUnread, 3)
        let event = try JSON.decoder.decode(ServerEvent.self,
            from: Data(#"{"type":"read","thread":"support","read":{"last_read_id":20,"unread_count":1}}"#.utf8))
        state.apply(.event(event))
        XCTAssertEqual(state.agent("support")?.lastReadId, 20)
        XCTAssertEqual(state.totalUnread, 1)
        state.apply(.readState("support", ReadState(lastReadId: 15, unreadCount: 2)))
        XCTAssertEqual(state.totalUnread, 1)
        state.apply(.agentsLoaded([summary])) // An older GET finishes after the read event.
        XCTAssertEqual(state.agent("support")?.lastReadId, 20)
        XCTAssertEqual(state.totalUnread, 1)
    }

    func testAStaleInboxLoadKeepsANewerLastMessage() {
        var state = AppState()
        state.apply(.agentsLoaded([agent("trader", last: msg(5, "trader"))]))
        state.apply(.event(ServerEvent(type: "message", message: msg(9, "trader", text: "Back online."))))
        // The reconnect refresh started before message 9 and finishes after it.
        state.apply(.agentsLoaded([agent("trader", last: msg(5, "trader"))]))
        XCTAssertEqual(state.agent("trader")?.lastMessage?.text, "Back online.")
        state.apply(.agentsLoaded([agent("trader", last: msg(12, "trader", text: "Newer"))]))
        XCTAssertEqual(state.agent("trader")?.lastMessage?.id, 12)
    }

    func testSlashCommandSuggestionsMatchOnlyCommandDrafts() {
        let commands = SlashCommand.builtIn
        XCTAssertEqual(SlashCommand.suggestions(for: "/", commands: commands).count, 5)
        XCTAssertEqual(SlashCommand.suggestions(for: "/st", commands: commands).map(\.name), ["stop", "status"])
        XCTAssertEqual(SlashCommand.suggestions(for: "/RE", commands: commands).map(\.name), ["reset"])
        XCTAssertTrue(SlashCommand.suggestions(for: "/stop", commands: commands).isEmpty)
        XCTAssertTrue(SlashCommand.suggestions(for: "/stop now", commands: commands).isEmpty)
        XCTAssertTrue(SlashCommand.suggestions(for: "hello /st", commands: commands).isEmpty)
        XCTAssertTrue(SlashCommand.suggestions(for: "/unknown", commands: commands).isEmpty)
    }

    func testUnreadFieldsAreBackwardCompatible() throws {
        let old = try JSON.decoder.decode(AgentSummary.self,
            from: Data(#"{"name":"support","state":{"working":false},"needs_you":false}"#.utf8))
        XCTAssertNil(old.unreadCount)
        let current = try JSON.decoder.decode(AgentSummary.self,
            from: Data(#"{"name":"support","state":{"working":false},"needs_you":false,"last_read_id":42,"unread_count":5}"#.utf8))
        XCTAssertEqual(current.lastReadId, 42)
        XCTAssertEqual(current.unreadCount, 5)
    }

    func testTasksFilterDoesNotReuseOrdinaryAgentRows() {
        var state = AppState()
        state.apply(.agentsLoaded([agent("support", working: true)]))
        XCTAssertEqual(state.filter, .all)
        state.apply(.setFilter(.tasks))
        XCTAssertTrue(state.inboxRows.isEmpty)
        XCTAssertEqual(InboxFilter.tasks.title, "Tasks")
        state.apply(.setFilter(.all))
        XCTAssertEqual(state.inboxRows.map(\.name), ["support"])
    }

    func testWorkerTaskDecodesActualLifecycleAndCursor() throws {
        let data = Data(#"{"id":"work","agent":"support","state":"running","progress":"Tool activity observed","cursor":42,"updated_at":"2026-01-01T00:00:00Z"}"#.utf8)
        var task = try JSON.decoder.decode(WorkerTask.self, from: data)
        XCTAssertTrue(task.isActive)
        XCTAssertEqual(task.cursor, 42)
        XCTAssertEqual(task.progress, "Tool activity observed")
        task.state = "completed"
        XCTAssertFalse(task.isActive)
        task.state = "failed"
        XCTAssertFalse(task.isActive)
    }

    func testActiveRunsEventsDeduplicateWorkingAppChatsAndKeepBackgroundRuns() throws {
        var state = AppState()
        state.apply(.paired(server: URL(string: "https://g.example")!, deviceName: "phone"))
        state.apply(.agentsLoaded([
            agent("infra", working: true),
            agent("research", working: false),
        ]))
        let json = """
        {"type":"runs","runs":[
          {"id":"run-app","agent":"infra","kind":"app","app_thread":true,"state":"running","progress":"Writing","started_at":"2026-11-25T04:00:00Z","updated_at":"2026-11-25T04:00:01Z"},
          {"id":"run-app-idle","agent":"research","kind":"app","app_thread":true,"state":"queued","progress":"Waiting in router queue","started_at":"2026-11-25T04:00:01Z","updated_at":"2026-11-25T04:00:01Z"},
          {"id":"run-followup-thread","agent":"infra","kind":"followup","app_thread":true,"state":"running","progress":"Starting","started_at":"2026-11-25T04:00:02Z","updated_at":"2026-11-25T04:00:02Z"},
          {"id":"run-job","agent":"infra","kind":"job","label":"nightly","state":"running","progress":"Tool activity observed","started_at":"2026-11-25T04:00:02Z","updated_at":"2026-11-25T04:00:03Z"},
          {"id":"run-ask","agent":"research","kind":"ask","label":"code-review","state":"running","progress":"Tool activity observed","started_at":"2026-11-25T04:00:02Z","updated_at":"2026-11-25T04:00:03Z"},
          {"id":"run-review","agent":"infra","kind":"review","label":"claude: pr-59","state":"running","progress":"Tool activity observed","started_at":"2026-11-25T04:00:03Z","updated_at":"2026-11-25T04:00:04Z"},
          {"id":"task-9","agent":"infra","kind":"handoff","label":"ci-check","task_id":"task-9","state":"queued","progress":"Waiting in router queue","started_at":"2026-11-25T04:00:04Z","updated_at":"2026-11-25T04:00:04Z"}
        ]}
        """
        let event = try JSON.decoder.decode(ServerEvent.self, from: Data(json.utf8))
        state.apply(.event(event))
        XCTAssertEqual(state.activeRuns.count, 7)
        XCTAssertEqual(state.backgroundRuns.map(\.id), ["run-app-idle", "run-job", "run-ask", "run-review", "task-9"], "in-thread runs for working agents are not duplicated, while separate-session jobs and idle queued runs stay visible")
        XCTAssertEqual(state.backgroundRuns[1].kindTitle, "Scheduled job")
        XCTAssertEqual(state.backgroundRuns[2].kindTitle, "Agent request")
        XCTAssertEqual(state.backgroundRuns[3].kindTitle, "Code review")
        XCTAssertEqual(state.backgroundRuns[4].kindTitle, "Background task")
        XCTAssertEqual(state.runningCount, 6)

        let clear = try JSON.decoder.decode(ServerEvent.self, from: Data(#"{"type":"runs","runs":[]}"#.utf8))
        state.apply(.event(clear))
        XCTAssertTrue(state.activeRuns.isEmpty)
        XCTAssertTrue(state.backgroundRuns.isEmpty)
        XCTAssertEqual(state.runningCount, 1)

        state.apply(.activeRunsLoaded(event.runs ?? []))
        XCTAssertEqual(state.activeRuns.count, 7)
        state.apply(.connection(.disconnected))
        XCTAssertTrue(state.activeRuns.isEmpty, "disconnect clears stale active runs until reconnect")
    }

    func testInboxOrder() {
        var s = AppState()
        s.apply(.agentsLoaded([
            agent("builder"),
            agent("mailbox", last: msg(5, "mailbox")),
            agent("trader", last: msg(3, "trader"), working: true),
            agent("infra", last: msg(2), needsYou: true),
            agent("research", last: msg(9, "research")),
        ]))
        XCTAssertEqual(s.sortedAgents.map(\.name), ["infra", "trader", "research", "mailbox", "builder"])
        s.apply(.setFilter(.running))
        XCTAssertEqual(s.inboxRows.map(\.name), ["trader"])
        s.apply(.setFilter(.needsYou))
        XCTAssertEqual(s.inboxRows.map(\.name), ["infra"])
    }

    func testMessageEventsUpsertAndStream() {
        var s = AppState()
        s.apply(.agentsLoaded([agent("infra")]))
        s.apply(.threadLoaded("infra", [msg(1, role: .user, text: "what broke?")], .idle))

        s.apply(.event(ServerEvent(type: "message", message: msg(2, text: "", status: .streaming))))
        s.apply(.event(ServerEvent(type: "delta", id: 2, thread: "infra", text: "The queue")))
        XCTAssertEqual(s.thread("infra").streaming[2], "The queue")
        XCTAssertEqual(s.thread("infra").messages.map(\.id), [1, 2])

        s.apply(.event(ServerEvent(type: "message", message: msg(2, text: "The queue times out.", actions: ["Approve"]))))
        XCTAssertNil(s.thread("infra").streaming[2], "finished replies stop streaming")
        XCTAssertEqual(s.thread("infra").messages.last?.text, "The queue times out.")
        XCTAssertEqual(s.agent("infra")?.lastMessage?.id, 2)
        XCTAssertTrue(s.agent("infra")?.needsYou == true)

        s.apply(.event(ServerEvent(type: "message", message: msg(2, text: "The queue times out.", actions: ["Approve"], answer: "Approve"))))
        XCTAssertFalse(s.agent("infra")?.needsYou == true, "answered buttons don't need you")
    }

    func testHistoryLoadPreservesRepliesReceivedDuringRequest() {
        var s = AppState()
        s.apply(.threadLoading("support"))
        s.apply(.event(ServerEvent(type: "message", message: msg(2, "support", text: "", status: .streaming))))
        s.apply(.event(ServerEvent(type: "delta", id: 2, thread: "support", text: "Hello")))
        s.apply(.event(ServerEvent(type: "message", message: msg(2, "support", text: "Hello"))))
        s.apply(.threadLoaded("support", [msg(1, "support", role: .user)], .idle))
        XCTAssertEqual(s.thread("support").messages.map(\.id), [1, 2])
        XCTAssertEqual(s.thread("support").messages.last?.text, "Hello")
        XCTAssertNil(s.thread("support").streaming[2])
    }

    func testHistoryLoadReconcilesUpdatesToTheSameMessage() {
        var state = AppState()
        var live = msg(2, "support", text: "Live update")
        live.updatedAt = Date(timeIntervalSince1970: 20)
        var snapshot = msg(2, "support", text: "Older snapshot")
        snapshot.updatedAt = Date(timeIntervalSince1970: 10)
        state.apply(.threadLoading("support"))
        state.apply(.event(ServerEvent(type: "message", message: live)))
        state.apply(.threadLoaded("support", [snapshot], .idle))
        XCTAssertEqual(state.thread("support").messages.first?.text, "Live update")

        snapshot.text = "Newer snapshot"
        snapshot.updatedAt = Date(timeIntervalSince1970: 30)
        state.apply(.threadLoading("support"))
        state.apply(.event(ServerEvent(type: "message", message: live)))
        state.apply(.threadLoaded("support", [snapshot], .idle))
        XCTAssertEqual(state.thread("support").messages.first?.text, "Newer snapshot")
    }

    func testFailedHistoryLoadDoesNotReplayOldUpdatesOnRetry() {
        var state = AppState()
        state.apply(.threadLoading("support"))
        state.apply(.event(ServerEvent(type: "message", message: msg(2, "support", text: "Old event"))))
        state.apply(.threadFailed("support", "Offline"))
        state.apply(.threadLoading("support"))
        state.apply(.threadLoaded("support", [], .idle))
        XCTAssertTrue(state.thread("support").messages.isEmpty)
    }

    func testUnloadedThreadsDontCollectPartialHistory() {
        var s = AppState()
        s.apply(.agentsLoaded([agent("infra")]))
        s.apply(.event(ServerEvent(type: "message", message: msg(7))))
        XCTAssertTrue(s.thread("infra").messages.isEmpty)
        XCTAssertEqual(s.agent("infra")?.lastMessage?.id, 7, "the inbox still updates")
    }

    func testAgentStateEvents() {
        var s = AppState()
        s.apply(.agentsLoaded([agent("infra")]))
        s.apply(.event(ServerEvent(type: "agent", agent: "infra", state: AgentState(working: true, detail: "Writing", since: nil))))
        XCTAssertTrue(s.agent("infra")!.state.working)
        XCTAssertEqual(s.inboxRows.first?.name, "infra")
    }

    func testSentClearsDraftAndReply() {
        var s = AppState()
        s.apply(.threadLoaded("infra", [], .idle))
        s.apply(.draft("infra", "hello"))
        s.apply(.replyTo("infra", 4))
        s.apply(.sent(msg(5, role: .user, text: "hello")))
        XCTAssertEqual(s.thread("infra").draft, "")
        XCTAssertNil(s.thread("infra").replyTo)
        XCTAssertEqual(s.thread("infra").messages.map(\.id), [5])
    }

    func testSendConfirmationIsRecordedAfterItsLiveMessageEvent() {
        var state = AppState()
        let message = msg(5, "support", role: .user, text: "hello")
        state.apply(.threadLoaded("support", [], .idle))
        state.apply(.event(ServerEvent(type: "message", message: message)))
        XCTAssertNil(state.thread("support").lastSentMessageID)
        state.apply(.sent(message))
        XCTAssertEqual(state.thread("support").lastSentMessageID, message.id)
        XCTAssertEqual(state.thread("support").messages.map(\.id), [message.id])
        XCTAssertNil(state.thread("sales").lastSentMessageID)
    }

    func testSendConfirmationPrecedesItsLiveEventAndTracksLaterSends() {
        var state = AppState()
        let first = msg(5, "support", role: .user, text: "hello")
        let second = msg(6, "support", role: .user, text: "follow up")
        state.apply(.threadLoaded("support", [], .idle))
        state.apply(.sending("support", true))
        state.apply(.sending("support", false)) // A failed send has no confirmation.
        XCTAssertNil(state.thread("support").lastSentMessageID)
        state.apply(.sent(first))
        state.apply(.event(ServerEvent(type: "message", message: first)))
        XCTAssertEqual(state.thread("support").messages.map(\.id), [first.id])
        XCTAssertEqual(state.thread("support").lastSentMessageID, first.id)
        state.apply(.sent(second))
        XCTAssertEqual(state.thread("support").lastSentMessageID, second.id)
    }

    func testCancellingReplyPreservesDraftAndOtherThreadsSelection() {
        var s = AppState()
        s.apply(.draft("infra", "My unfinished reply"))
        s.apply(.replyTo("infra", 4))
        s.apply(.replyTo("research", 8))
        s.apply(.replyTo("infra", nil))
        XCTAssertNil(s.thread("infra").replyTo)
        XCTAssertEqual(s.thread("infra").draft, "My unfinished reply")
        XCTAssertEqual(s.thread("research").replyTo, 8)
    }

    func testFileOnlyReplyPreviewNamesTheAttachment() {
        var original = msg(4, text: "")
        original.files = [AppFile(id: "file", name: "summary.pdf", mime: "application/pdf", size: 12)]
        XCTAssertEqual(original.replyPreview, "summary.pdf")
    }

    func testAThreadCanQuoteAJobRunItAsksAbout() {
        var s = AppState()
        s.apply(.agentsLoaded([agent("infra")]))
        s.apply(.threadLoaded("infra", [msg(1)], .idle))
        let run = msg(8, text: "2 timeouts overnight.", job: "nightly")
        s.apply(.jobsLoaded([JobSummary(name: "nightly", agent: "infra", lastRun: run, runs: 1, problems: 0)]))
        XCTAssertNil(s.thread("infra").message(8), "job runs aren't in the conversation")
        XCTAssertEqual(s.quoted(8, in: "infra")?.text, "2 timeouts overnight.")
        s.apply(.jobRunsLoaded("nightly", [msg(6, text: "Older run", job: "nightly"), run]))
        XCTAssertEqual(s.quoted(6, in: "infra")?.text, "Older run")
        XCTAssertEqual(s.quoted(1, in: "infra")?.id, 1)
        XCTAssertFalse(msg(9, job: "background").isScheduledJob)
        XCTAssertTrue(run.isScheduledJob)
    }

    func testJobRunsUpdateFromEvents() {
        var s = AppState()
        s.apply(.agentsLoaded([agent("infra")]))
        s.apply(.threadLoaded("infra", [msg(1)], .idle))
        s.apply(.jobsLoaded([JobSummary(name: "nightly", agent: "infra", lastRun: msg(3, job: "nightly"), runs: 1, problems: 0)]))
        s.apply(.jobRunsLoaded("nightly", [msg(3, job: "nightly")]))
        s.apply(.event(ServerEvent(type: "job", message: msg(8, job: "nightly"))))
        XCTAssertEqual(s.thread("infra").messages.map(\.id), [1])
        XCTAssertNotEqual(s.agent("infra")?.lastMessage?.id, 8)
        XCTAssertEqual(s.jobs[0].runs, 2)
        XCTAssertEqual(s.jobs[0].lastRun.id, 8)
        XCTAssertEqual(s.jobRuns["nightly"]?.map(\.id), [8, 3])
    }

    func testScreens() {
        var s = AppState()
        XCTAssertEqual(s.currentScreen, "pair")
        s.apply(.paired(server: URL(string: "https://g.example")!, deviceName: "phone"))
        XCTAssertEqual(s.currentScreen, "inbox")
        s.apply(.push(.thread("infra")))
        XCTAssertEqual(s.currentScreen, "thread:infra")
        s.apply(.attachOpen("infra"))
        XCTAssertEqual(s.currentScreen, "attach")
        s.apply(.attachClose)
        s.apply(.driveStart("infra"))
        XCTAssertEqual(s.currentScreen, "drive")
        s.apply(.driveExit)
        s.apply(.unpaired(reason: "gone"))
        XCTAssertEqual(s.currentScreen, "pair")
        XCTAssertEqual(s.pairing.error, "gone")
    }

    func testDriveFlow() {
        var s = AppState()
        s.apply(.driveStart("infra"))
        XCTAssertEqual(s.drive.phase, .listening)
        s.apply(.driveHeard("did the fix"))
        s.apply(.driveAsked("Did the fix ship?", after: 9))
        XCTAssertEqual(s.drive.phase, .thinking)
        XCTAssertEqual(s.drive.heard, "")
        s.apply(.driveAnswered("Yes.", details: true))
        XCTAssertEqual(s.drive.phase, .speaking)
        XCTAssertEqual(s.drive.lastAnswer, "Yes.")
        s.apply(.driveShortAnswers(false))
        s.apply(.driveExit)
        XCTAssertFalse(s.drive.active)
        XCTAssertFalse(s.drive.shortAnswers, "the short-answers choice survives exit")
    }

    func testDriveSelectorPrioritizesUnreadsAndCountsOtherAgentUnreads() {
        XCTAssertNil(AgentSummary.unreadBadgeText(0))
        XCTAssertNil(AgentSummary.unreadBadgeText(-3))
        XCTAssertEqual(AgentSummary.unreadBadgeText(5), "5")
        XCTAssertEqual(AgentSummary.unreadBadgeText(99), "99")
        XCTAssertEqual(AgentSummary.unreadBadgeText(120), "99+")

        var sales = agent("sales", last: msg(8, "sales"))
        sales.unreadCount = 2
        var alerts = agent("alerts", last: msg(4, "alerts"), needsYou: true)
        alerts.unreadCount = 1
        var support = agent("support", last: msg(10, "support"), working: true)
        support.unreadCount = 0
        var social = agent("social", last: msg(12, "social"))
        social.unreadCount = -1 // malformed negative count clamps to zero
        let idle = agent("billing")

        var s = AppState()
        s.apply(.agentsLoaded([idle, social, support, sales, alerts]))

        XCTAssertEqual(social.unread, 0)
        // Unread agents come first (needs-you before latest activity), then read agents in inbox order.
        XCTAssertEqual(s.driveSelectorAgents.map(\.name), ["alerts", "sales", "support", "social", "billing"])

        // Before picking a Drive agent, all unread agents count toward the switcher badge.
        XCTAssertEqual(s.driveOtherUnreadCount, 3)

        // While talking to sales, only other agents' unreads show on the switcher button.
        s.apply(.driveStart("sales"))
        XCTAssertEqual(s.driveOtherUnreadCount, 1)

        // Switching to support surfaces both alerts (1) and sales (2).
        s.apply(.driveAgent("support"))
        XCTAssertEqual(s.driveOtherUnreadCount, 3)

        // Clearing alerts' unreads updates both count and ordering.
        s.apply(.readState("alerts", ReadState(lastReadId: 4, unreadCount: 0)))
        XCTAssertEqual(s.driveOtherUnreadCount, 2)
        XCTAssertEqual(s.driveSelectorAgents.map(\.name), ["sales", "alerts", "support", "social", "billing"])

        // When no agents have unreads, driveSelectorAgents matches sortedAgents.
        s.apply(.readState("sales", ReadState(lastReadId: 8, unreadCount: 0)))
        XCTAssertEqual(s.driveOtherUnreadCount, 0)
        XCTAssertEqual(s.driveSelectorAgents.map(\.name), s.sortedAgents.map(\.name))
    }

    func testDriveAgentPickerAndTranscriptAreMutuallyExclusiveAndDismissOnSwitch() {
        var s = AppState()
        s.apply(.driveStart("support"))
        XCTAssertFalse(s.drive.agentPickerPresented)
        XCTAssertFalse(s.drive.transcriptPresented)

        s.apply(.driveAgentPicker(true))
        XCTAssertTrue(s.drive.agentPickerPresented)
        XCTAssertFalse(s.drive.transcriptPresented)

        s.apply(.driveTranscript(true))
        XCTAssertTrue(s.drive.transcriptPresented)
        XCTAssertFalse(s.drive.agentPickerPresented)

        s.apply(.driveAgentPicker(true))
        XCTAssertTrue(s.drive.agentPickerPresented)
        XCTAssertFalse(s.drive.transcriptPresented)

        s.apply(.driveAgent("sales"))
        XCTAssertEqual(s.drive.agent, "sales")
        XCTAssertFalse(s.drive.agentPickerPresented)
        XCTAssertFalse(s.drive.transcriptPresented)

        s.apply(.driveAgentPicker(true))
        s.apply(.driveExit)
        XCTAssertFalse(s.drive.agentPickerPresented)
    }

    func testAgentTreeStartsCollapsedRollsUpActiveUnreadsAndHandlesIgnoreEvents() throws {
        // Backward-compatible decoding without tree fields.
        let legacy = try JSON.decoder.decode(AgentSummary.self,
            from: Data(#"{"name":"support","state":{"working":false},"needs_you":false}"#.utf8))
        XCTAssertNil(legacy.parent)
        XCTAssertFalse(legacy.isReport)
        XCTAssertFalse(legacy.isParentIgnored)

        let nested = try JSON.decoder.decode(AgentSummary.self,
            from: Data(#"{"name":"sales","state":{"working":false},"needs_you":false,"parent":"coo","parent_ignored":true,"unread_count":4}"#.utf8))
        XCTAssertEqual(nested.parent, "coo")
        XCTAssertTrue(nested.isReport)
        XCTAssertTrue(nested.isParentIgnored)

        var coo = agent("coo", last: msg(2, "coo"))
        coo.unreadCount = 1
        var sales = agent("sales", last: msg(10, "sales"), needsYou: true)
        sales.parent = "coo"
        sales.unreadCount = 2
        var alerts = agent("alerts", last: msg(12, "alerts"))
        alerts.parent = "coo"
        alerts.parentIgnored = true
        alerts.unreadCount = 5
        var solo = agent("solo", last: msg(6, "solo"))
        solo.unreadCount = 0

        var s = AppState()
        s.apply(.agentsLoaded([solo, alerts, sales, coo]))

        // Parents start collapsed by default.
        XCTAssertFalse(s.isParentExpanded("coo"))
        XCTAssertTrue(s.hasReports("coo"))
        XCTAssertFalse(s.hasReports("solo"))

        // Top-level list omits nested reports and bubbles COO up because active report sales needsYou.
        XCTAssertEqual(s.topLevelAgents.map(\.name), ["coo", "solo"])
        XCTAssertEqual(s.reports(of: "coo").map(\.name), ["sales", "alerts"])

        // Collapsed parent rolls up own + active reports (excluding ignored alerts).
        XCTAssertEqual(s.rollupUnread(for: s.agent("coo")!), 3)
        XCTAssertEqual(s.rollupUnread(for: s.agent("solo")!), 0)

        // Expanded parent shows only its own unread count to avoid double-counting.
        s.apply(.toggleParentExpanded("coo"))
        XCTAssertTrue(s.isParentExpanded("coo"))
        XCTAssertEqual(s.rollupUnread(for: s.agent("coo")!), 1)

        // Collapsing again restores rollup; live agent_prefs event updates rollup immediately.
        s.apply(.toggleParentExpanded("coo"))
        XCTAssertFalse(s.isParentExpanded("coo"))
        let unignore = try JSON.decoder.decode(ServerEvent.self,
            from: Data(#"{"type":"agent_prefs","agent":"alerts","parent_ignored":false}"#.utf8))
        s.apply(.event(unignore))
        XCTAssertFalse(s.agent("alerts")!.isParentIgnored)
        XCTAssertEqual(s.rollupUnread(for: s.agent("coo")!), 8)

        s.apply(.agentParentIgnored("sales", true))
        XCTAssertTrue(s.agent("sales")!.isParentIgnored)
        XCTAssertEqual(s.rollupUnread(for: s.agent("coo")!), 6)

        // Running and needsYou filters stay flat so active reports aren't hidden inside collapsed parents.
        let workingEvent = try JSON.decoder.decode(ServerEvent.self,
            from: Data(#"{"type":"agent","agent":"sales","state":{"working":true,"detail":"Drafting"}}"#.utf8))
        s.apply(.event(workingEvent))
        s.apply(.setFilter(.running))
        XCTAssertEqual(s.inboxRows.map(\.name), ["sales"])
        s.apply(.setFilter(.needsYou))
        XCTAssertEqual(s.inboxRows.map(\.name), ["sales"])

        // Orphaned reports whose parent isn't in `agents` still surface at top level.
        var orphan = agent("orphan", last: msg(1, "orphan"))
        orphan.parent = "missing-parent"
        s.apply(.agentsLoaded([coo, sales, orphan]))
        XCTAssertEqual(s.topLevelAgents.map(\.name), ["coo", "orphan"])
    }

    func testSpokenPart() {
        let m = msg(1, text: "Yes, it's live.\n---\nDeployed at 7:58.")
        XCTAssertEqual(m.spokenPart.spoken, "Yes, it's live.")
        XCTAssertTrue(m.spokenPart.hasDetails)
        XCTAssertFalse(msg(2, text: "Just this.").spokenPart.hasDetails)
    }

    func testSegments() {
        let s = Segment.parse("Here's a draft.\n\n```subject\nMoving our call\n```\n\nThen:\n```shell\nls -la\n```")
        XCTAssertEqual(s, [.prose("Here's a draft."), .code(info: "subject", text: "Moving our call"), .prose("Then:"), .code(info: "shell", text: "ls -la")])
        XCTAssertEqual(Segment.parse("```go\nfunc"), [.code(info: "go", text: "func")], "unclosed fences render while streaming")
    }

    func testPairLink() {
        let link = PairLink(URL(string: "ganclaw://pair?code=GDK7-BGTN&server=https%3A%2F%2Fganclaw.example.com")!)
        XCTAssertEqual(link?.code, "GDK7-BGTN")
        XCTAssertEqual(link?.server.absoluteString, "https://ganclaw.example.com")
        XCTAssertNil(PairLink(URL(string: "ganclaw://pair?code=X")!))
        XCTAssertNil(PairLink(URL(string: "ganclaw://pair?code=X&server=ftp://x")!))
    }

    func testDecodesServerJSON() throws {
        let json = """
        {"messages":[{"id":11,"thread":"infra","role":"agent","text":"hi","files":[{"id":"f1","name":"fix.diff","mime":"text/x-diff","size":10}],
        "actions":["Approve"],"status":"done","reply_to":3,"created_at":"2026-10-26T01:04:54.518Z","updated_at":"2026-10-26T01:04:54.518123456Z"}],
        "state":{"working":true,"detail":"Writing","since":"2026-10-26T01:04:54.518123456-04:00"}}
        """
        let page = try JSON.decoder.decode(APIClient.ThreadPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.messages[0].replyTo, 3)
        XCTAssertEqual(page.messages[0].files[0].badge, "DIFF")
        XCTAssertEqual(page.messages[0].pendingActions, ["Approve"])
        XCTAssertTrue(page.state.working)
        XCTAssertNotNil(page.state.since)
    }

    func testInitials() {
        XCTAssertEqual(AgentNames.initials("infra"), "IN")
        XCTAssertEqual(AgentNames.initials("research"), "RS")
        XCTAssertEqual(AgentNames.initials("trader"), "TR")
        XCTAssertEqual(AgentNames.initials("log-checker"), "LC")
    }

    func testDraftAttachmentsStageUploadFailRetryRemoveAndStayPerThread() {
        var s = AppState()
        let first = PendingAttachment(id: "a1", name: "pasted.png", mime: "image/png", size: 120)
        let second = PendingAttachment(id: "a2", name: "pasted.jpg", mime: "image/jpeg", size: 240)
        let uploaded = AppFile(id: "f1", name: "pasted.png", mime: "image/png", size: 120)

        s.apply(.draft("support", "Look at this"))
        s.apply(.draftAttachmentAdded("support", first))
        XCTAssertFalse(s.attach.presented)
        XCTAssertEqual(s.thread("support").draftAttachments, [first])
        XCTAssertTrue(s.thread("sales").draftAttachments.isEmpty)
        XCTAssertTrue(s.thread("support").hasUploadingAttachments)
        XCTAssertFalse(s.thread("support").canSend, "sending waits until inline uploads finish")

        s.apply(.draft("support", ""))
        s.apply(.draftAttachmentUploaded("support", "a1", uploaded))
        XCTAssertFalse(s.thread("support").hasUploadingAttachments)
        XCTAssertTrue(s.thread("support").canSend, "an uploaded inline image can be sent with no text")

        s.apply(.draftAttachmentAdded("support", second))
        s.apply(.draftAttachmentFailed("support", "a2", "Upload failed"))
        XCTAssertTrue(s.thread("support").hasFailedAttachments)
        XCTAssertFalse(s.thread("support").canSend, "failed inline uploads block send until retried or removed")

        s.apply(.draftAttachmentRetrying("support", "a2"))
        XCTAssertFalse(s.thread("support").hasFailedAttachments)
        XCTAssertTrue(s.thread("support").hasUploadingAttachments)
        XCTAssertFalse(s.thread("support").canSend)

        s.apply(.draftAttachmentRemoved("support", "a2"))
        XCTAssertTrue(s.thread("support").canSend)

        // Unrelated sends (.sent alone) must not wipe staged inline images.
        s.apply(.sent(msg(10, "support", role: .user, text: "Approve")))
        XCTAssertEqual(s.thread("support").draftAttachments.map(\.id), ["a1"])

        // Clearing only the sent IDs keeps any attachment pasted mid-send.
        s.apply(.draftAttachmentAdded("support", second))
        s.apply(.draftAttachmentsCleared("support", ["a1"]))
        XCTAssertEqual(s.thread("support").draftAttachments.map(\.id), ["a2"])
    }
}
