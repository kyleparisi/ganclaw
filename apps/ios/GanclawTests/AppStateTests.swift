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

    func testIndentedFencesAndFencesAfterHTMLTags() {
        let nested = "1. Install:\n    ```bash\n    npm i\n    ```\nDone"
        XCTAssertEqual(Segment.parse(nested), [
            .prose("1. Install:"), .code(info: "bash", text: "    npm i"), .prose("Done")
        ])
        XCTAssertEqual(Segment.parse("```\ncode\n    ```\nDone"), [
            .code(info: "", text: "code"), .prose("Done")
        ])
        XCTAssertEqual(Segment.parse("<details>\n```\ncode\n```\nDone"), [
            .prose("<details>"), .code(info: "", text: "code"), .prose("Done")
        ])
        XCTAssertEqual(Segment.parse("<pre>\n```\ncode\n```\nDone"), [
            .prose("<pre>"), .code(info: "", text: "code"), .prose("Done")
        ])
    }

    func testSegmentTables() {
        let md = """
        Summary before:

        | Service | Status | Latency | Notes |
        | :--- | :---: | ---: | --- |
        | API | **OK** | 42ms | `GET /health` |
        | Worker | Degraded | 310ms | Retry queue<br>backing up |

        After note.
        """
        let segments = Segment.parse(md)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0], .prose("Summary before:"))
        XCTAssertEqual(segments[2], .prose("After note."))
        guard case .table(let table) = segments[1] else {
            return XCTFail("expected table segment")
        }
        XCTAssertEqual(table.headers, ["Service", "Status", "Latency", "Notes"])
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing, .leading])
        XCTAssertEqual(table.rows, [
            ["API", "**OK**", "42ms", "`GET /health`"],
            ["Worker", "Degraded", "310ms", "Retry queue<br>backing up"],
        ])
        XCTAssertTrue(table.raw.hasPrefix("| Service | Status | Latency | Notes |"))
        XCTAssertEqual(
            table.csv,
            "Service,Status,Latency,Notes\nAPI,**OK**,42ms,`GET /health`\nWorker,Degraded,310ms,\"Retry queue\nbacking up\""
        )
    }

    func testSegmentTableEdgeCases() {
        // Escaped pipes (including inside code spans per GFM §4.10), empty cells, and ragged rows.
        let special = """
        | Expr | Meaning | Extra |
        | --- | --- | --- |
        | `a \\| b` | a \\| b | |
        | short |
        | one | two | three | four |
        """
        guard case .table(let t)? = Segment.parse(special).first else {
            return XCTFail("expected table")
        }
        XCTAssertEqual(t.rows, [
            ["`a | b`", "a | b", ""],
            ["short", "", ""],
            ["one", "two", "three"],
        ])

        // Tables without outer pipes.
        let bare = "Name | Value\n--- | ---:\nAlpha | 10"
        guard case .table(let bareTable)? = Segment.parse(bare).first else {
            return XCTFail("expected bare table")
        }
        XCTAssertEqual(bareTable.headers, ["Name", "Value"])
        XCTAssertEqual(bareTable.alignments, [.leading, .trailing])
        XCTAssertEqual(bareTable.rows, [["Alpha", "10"]])

        // Single-column table with pipe-free header and piped delimiter (GFM),
        // including 1-dash and 2-dash delimiters.
        let singleCol = "Name\n| --- |\nAlice\nBob"
        guard case .table(let singleTable)? = Segment.parse(singleCol).first else {
            return XCTFail("expected single-column table")
        }
        XCTAssertEqual(singleTable.headers, ["Name"])
        XCTAssertEqual(singleTable.alignments, [.leading])
        XCTAssertEqual(singleTable.rows, [["Alice"], ["Bob"]])

        guard case .table(let oneDash)? = Segment.parse("| Name |\n| - |\n| Alice |").first else {
            return XCTFail("expected 1-dash single-column table")
        }
        XCTAssertEqual(oneDash.headers, ["Name"])
        XCTAssertEqual(oneDash.rows, [["Alice"]])

        guard case .table(let twoDash)? = Segment.parse("| Name |\n| --: |\n| Alice |").first else {
            return XCTFail("expected 2-dash single-column table")
        }
        XCTAssertEqual(twoDash.alignments, [.trailing])
        XCTAssertEqual(twoDash.rows, [["Alice"]])

        // Setext-style underline without pipes stays prose.
        let setext = "Heading\n---\nBody"
        XCTAssertEqual(Segment.parse(setext), [.prose(setext)])

        // Empty block markers cannot be table headers and terminate tables.
        let emptyHeadingHeader = "#\n| --- |\nAlice"
        XCTAssertEqual(Segment.parse(emptyHeadingHeader), [.prose(emptyHeadingHeader)])
        let emptyListHeader = "-\n| --- |\nAlice"
        XCTAssertEqual(Segment.parse(emptyListHeader), [.prose(emptyListHeader)])
        let terminatedByEmptyMarkers = "| A | B |\n| --- | --- |\n| 1 | 2 |\n#\n-"
        let termSegments = Segment.parse(terminatedByEmptyMarkers)
        XCTAssertEqual(termSegments.count, 2)
        if case .table(let termTable) = termSegments[0] {
            XCTAssertEqual(termTable.rows, [["1", "2"]])
        } else {
            XCTFail("expected table before empty markers")
        }
        XCTAssertEqual(termSegments[1], .prose("#\n-"))

        // Four-space-indented code blocks with table-shaped lines stay prose, not tables.
        let indented = "    | A | B |\n    | --- | --- |\n    | 1 | 2 |"
        XCTAssertEqual(Segment.parse(indented), [.prose(indented.trimmingCharacters(in: .whitespacesAndNewlines))])

        // HTML blocks cannot become table headers and terminate preceding tables.
        let htmlHeader = "<div>\n| --- |\nAlice"
        XCTAssertEqual(Segment.parse(htmlHeader), [.prose(htmlHeader)])
        let htmlAfterTable = "| A | B |\n| --- | --- |\n| 1 | 2 |\n<div>\nhello\n</div>"
        let htmlSegments = Segment.parse(htmlAfterTable)
        XCTAssertEqual(htmlSegments.count, 2)
        if case .table(let htmlTable) = htmlSegments[0] {
            XCTAssertEqual(htmlTable.rows, [["1", "2"]])
        } else {
            XCTFail("expected table before HTML block")
        }
        XCTAssertEqual(htmlSegments[1], .prose("<div>\nhello\n</div>"))

        // Inline HTML inside table cells still parses as table rows.
        let inlineHTML = "| Label | Value |\n| --- | --- |\n<b>Total</b> | 10"
        guard case .table(let inlineHTMLTable)? = Segment.parse(inlineHTML).first else {
            return XCTFail("expected table with inline HTML cell")
        }
        XCTAssertEqual(inlineHTMLTable.rows, [["<b>Total</b>", "10"]])

        // Tables inside tilde-fenced code blocks stay code, not tables.
        let tildeFenced = "~~~markdown\n| A | B |\n| --- | --- |\n| 1 | 2 |\n~~~"
        XCTAssertEqual(Segment.parse(tildeFenced), [.code(info: "markdown", text: "| A | B |\n| --- | --- |\n| 1 | 2 |")])

        // Tables inside HTML blocks (block tag, comment, raw tag, CDATA, PI, declaration)
        // stay prose, while tables after the closing boundary parse normally.
        let divWithTableThenReal = """
        <div>
        | A | B |
        | --- | --- |
        | 1 | 2 |
        </div>

        | Real | Col |
        | --- | --- |
        | x | y |
        """
        let divSegments = Segment.parse(divWithTableThenReal)
        XCTAssertEqual(divSegments.count, 2)
        XCTAssertEqual(divSegments[0], .prose("<div>\n| A | B |\n| --- | --- |\n| 1 | 2 |\n</div>"))
        if case .table(let realTable) = divSegments[1] {
            XCTAssertEqual(realTable.headers, ["Real", "Col"])
            XCTAssertEqual(realTable.rows, [["x", "y"]])
        } else {
            XCTFail("expected table after HTML block ends")
        }

        let commentBlock = "<!--\n| A | B |\n| --- | --- |\n| 1 | 2 |\n-->\n| After | OK |\n| --- | --- |\n| 3 | 4 |"
        let commentSegs = Segment.parse(commentBlock)
        XCTAssertEqual(commentSegs.count, 2)
        XCTAssertEqual(commentSegs[0], .prose("<!--\n| A | B |\n| --- | --- |\n| 1 | 2 |\n-->"))
        if case .table(let afterComment) = commentSegs[1] {
            XCTAssertEqual(afterComment.rows, [["3", "4"]])
        } else {
            XCTFail("expected table after HTML comment")
        }

        let preBlock = "<pre>\n| A | B |\n| --- | --- |\n\n| 1 | 2 |\n</pre>\n| After | Pre |\n| --- | --- |\n| 5 | 6 |"
        let preSegs = Segment.parse(preBlock)
        XCTAssertEqual(preSegs.count, 2)
        if case .table(let afterPre) = preSegs[1] {
            XCTAssertEqual(afterPre.rows, [["5", "6"]])
        } else {
            XCTFail("expected table after </pre>")
        }

        let cdataBlock = "<![CDATA[\n| A | B |\n| --- | --- |\n]]>\n| C | D |\n| --- | --- |\n| 7 | 8 |"
        let cdataSegs = Segment.parse(cdataBlock)
        XCTAssertEqual(cdataSegs.count, 2)
        if case .table(let afterCdata) = cdataSegs[1] {
            XCTAssertEqual(afterCdata.rows, [["7", "8"]])
        } else {
            XCTFail("expected table after CDATA")
        }

        let piBlock = "<?xml\n| A | B |\n| --- | --- |\n?>\n| P | I |\n| --- | --- |\n| 9 | 0 |"
        let piSegs = Segment.parse(piBlock)
        XCTAssertEqual(piSegs.count, 2)
        if case .table(let afterPI) = piSegs[1] {
            XCTAssertEqual(afterPI.rows, [["9", "0"]])
        } else {
            XCTFail("expected table after processing instruction")
        }

        let declBlock = "<!DOCTYPE\n| A | B |\n| --- | --- |\n>\n| D | E |\n| --- | --- |\n| 1 | 2 |"
        let declSegs = Segment.parse(declBlock)
        XCTAssertEqual(declSegs.count, 2)
        if case .table(let afterDecl) = declSegs[1] {
            XCTAssertEqual(afterDecl.rows, [["1", "2"]])
        } else {
            XCTFail("expected table after declaration")
        }

        // Fences inside an active HTML comment do not reset HTML block tracking.
        let fencedInsideComment = "<!--\n~~~\ncode\n~~~\n| A | B |\n| --- | --- |\n| 1 | 2 |\n-->\n| After | OK |\n| --- | --- |\n| 3 | 4 |"
        let commentFenceSegs = Segment.parse(fencedInsideComment)
        XCTAssertEqual(commentFenceSegs.count, 2)
        XCTAssertEqual(commentFenceSegs[0], .prose("<!--\n~~~\ncode\n~~~\n| A | B |\n| --- | --- |\n| 1 | 2 |\n-->"))
        if case .table(let afterCommentFence) = commentFenceSegs[1] {
            XCTAssertEqual(afterCommentFence.rows, [["3", "4"]])
        } else {
            XCTFail("expected table after HTML comment containing fences")
        }

        // CommonMark type 7 HTML blocks (standalone complete opening/closing tags)
        // absorb table-shaped lines until a blank line, but cannot interrupt a paragraph.
        let type7Open = "<custom-box class=\"x\">\n| A | B |\n| --- | --- |\n| 1 | 2 |\n</custom-box>\n\n| Real | T |\n| --- | --- |\n| a | b |"
        let type7Segs = Segment.parse(type7Open)
        XCTAssertEqual(type7Segs.count, 2)
        XCTAssertEqual(type7Segs[0], .prose("<custom-box class=\"x\">\n| A | B |\n| --- | --- |\n| 1 | 2 |\n</custom-box>"))
        if case .table(let afterType7) = type7Segs[1] {
            XCTAssertEqual(afterType7.rows, [["a", "b"]])
        } else {
            XCTFail("expected table after type 7 HTML block")
        }

        let type7Close = "</span>\n| A | B |\n| --- | --- |\n| 1 | 2 |"
        XCTAssertEqual(Segment.parse(type7Close), [.prose(type7Close)])

        // Type 7 cannot interrupt a paragraph: a table immediately after a paragraph + <span> still parses.
        let type7AfterPara = "Paragraph line\n<span>\n| A | B |\n| --- | --- |\n| 1 | 2 |"
        let type7ParaSegs = Segment.parse(type7AfterPara)
        XCTAssertEqual(type7ParaSegs.count, 2)
        XCTAssertEqual(type7ParaSegs[0], .prose("Paragraph line\n<span>"))
        if case .table(let tableAfterType7Para) = type7ParaSegs[1] {
            XCTAssertEqual(tableAfterType7Para.rows, [["1", "2"]])
        } else {
            XCTFail("expected table when type 7 tag could not interrupt preceding paragraph")
        }

        // Tables inside fenced code blocks stay code, never parsed as tables.
        let fenced = "```markdown\n| A | B |\n| --- | --- |\n| 1 | 2 |\n```"
        XCTAssertEqual(Segment.parse(fenced), [.code(info: "markdown", text: "| A | B |\n| --- | --- |\n| 1 | 2 |")])

        // Plain prose containing pipes without a valid delimiter row stays prose.
        let prose = "Run a | b\nnext line | here"
        XCTAssertEqual(Segment.parse(prose), [.prose(prose)])

        // Streaming header + delimiter before body rows arrive still parses cleanly.
        let streaming = "| Col A | Col B |\n| --- | --- |"
        guard case .table(let partial)? = Segment.parse(streaming).first else {
            return XCTFail("expected partial streaming table")
        }
        XCTAssertEqual(partial.headers, ["Col A", "Col B"])
        XCTAssertEqual(partial.rows, [])

        // CSV escapes commas and quotes per RFC 4180.
        let csvTable = MarkdownTable(
            headers: ["Item", "Quote"],
            alignments: [.leading, .leading],
            rows: [["A, B", "Say \"hi\""]],
            raw: ""
        )
        XCTAssertEqual(csvTable.csv, "Item,Quote\n\"A, B\",\"Say \"\"hi\"\"\"")
    }

    func testSegmentTableBackslashesAndPipeFreeBodyRows() {
        // Odd vs even backslash runs before pipes in both headers and body rows.
        let slashes = """
        | Escaped \\| Header | Trailing \\\\| Real Col |
        | --- | --- | --- |
        | a \\| b | end \\\\| right |
        | a \\\\\\| b | end \\\\\\\\| right2 |
        """
        guard case .table(let slashTable)? = Segment.parse(slashes).first else {
            return XCTFail("expected backslash table")
        }
        XCTAssertEqual(slashTable.headers, ["Escaped | Header", "Trailing \\\\", "Real Col"])
        XCTAssertEqual(slashTable.rows, [
            ["a | b", "end \\\\", "right"],
            ["a \\\\| b", "end \\\\\\\\", "right2"],
        ])

        // Pipe-free ragged body row stays inside the table and preserves following rows.
        let ragged = """
        | Name | Value |
        | --- | --- |
        Alpha
        | Beta | 2 |

        After paragraph.
        """
        let segments = Segment.parse(ragged)
        XCTAssertEqual(segments.count, 2)
        guard case .table(let raggedTable) = segments[0] else {
            return XCTFail("expected ragged table")
        }
        XCTAssertEqual(raggedTable.rows, [
            ["Alpha", ""],
            ["Beta", "2"],
        ])
        XCTAssertEqual(raggedTable.csv, "Name,Value\nAlpha,\nBeta,2")
        XCTAssertEqual(segments[1], .prose("After paragraph."))
    }

    func testSegmentTableUnmatchedAndEscapedBackticks() {
        // Unmatched backticks, escaped backticks, and code spans ending in a backslash
        // all follow GFM §4.10 (cells split on unescaped pipes before inline parsing).
        let unmatched = """
        | `Status | Owner |
        | --- | --- |
        | `draft | approved |
        | \\`literal | `ok \\| code` |
        | `a \\| b\\` | next |
        """
        guard case .table(let table)? = Segment.parse(unmatched).first else {
            return XCTFail("expected table with unmatched/escaped backticks")
        }
        XCTAssertEqual(table.headers, ["`Status", "Owner"])
        XCTAssertEqual(table.rows, [
            ["`draft", "approved"],
            ["\\`literal", "`ok | code`"],
            ["`a | b\\`", "next"],
        ])

        // Escaped backtick before a later real backtick must not swallow a pipe delimiter.
        let escapedThenSingle = """
        | Col A | Col B |
        | --- | --- |
        | \\`tick | `end |
        """
        guard case .table(let escapedTable)? = Segment.parse(escapedThenSingle).first else {
            return XCTFail("expected escaped backtick table")
        }
        XCTAssertEqual(escapedTable.rows, [["\\`tick", "`end"]])
    }

    func testLiveStreamingTableUpdatesViaAppState() {
        var s = AppState()
        s.apply(.agentsLoaded([agent("infra")]))
        s.apply(.threadLoaded("infra", [], .idle))
        let partial = "Metrics:\n\n| Service | Latency |\n| --- | ---: |\n| API | 18ms |"
        let full = partial + "\n| Worker | 64ms |"
        s.apply(.event(ServerEvent(type: "message", message: msg(42, "infra", text: "", status: .streaming))))
        s.apply(.event(ServerEvent(type: "delta", id: 42, thread: "infra", text: partial)))

        let text1 = s.liveMessageText(id: 42)
        XCTAssertEqual(text1, partial)
        XCTAssertEqual(Segment.table(at: 0, in: text1 ?? "")?.rows, [["API", "18ms"]])

        s.apply(.event(ServerEvent(type: "delta", id: 42, thread: "infra", text: full)))
        let text2 = s.liveMessageText(id: 42)
        XCTAssertEqual(text2, full)
        XCTAssertEqual(Segment.table(at: 0, in: text2 ?? "")?.rows, [["API", "18ms"], ["Worker", "64ms"]])

        s.apply(.event(ServerEvent(type: "message", message: msg(42, "infra", text: full, status: .done))))
        XCTAssertEqual(s.liveMessageText(id: 42), full)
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
