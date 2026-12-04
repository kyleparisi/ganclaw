import XCTest

final class LocalNotificationTests: XCTestCase {
    private func makeMessage(
        id: Int64 = 42,
        thread: String = "support",
        role: Role = .agent,
        text: String = "Deploy finished cleanly.",
        files: [AppFile] = [],
        status: MessageStatus = .done,
        job: String? = nil
    ) -> AppMessage {
        AppMessage(
            id: id,
            thread: thread,
            role: role,
            text: text,
            files: files,
            actions: [],
            answer: nil,
            status: status,
            job: job,
            replyTo: nil,
            provider: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    func testNotifiesForAgentReplyWhenAppIsInBackground() {
        let m = makeMessage(id: 101, thread: "sales-ops", text: "**All done!** Check [the report](https://example.com).")
        let note = LocalNotification.from(
            message: m,
            isAppActive: false,
            activeRoute: .thread("sales-ops"),
            driveAgent: nil
        )
        XCTAssertEqual(note, LocalNotification(
            id: "msg-101",
            title: "Sales Ops",
            body: "All done! Check the report.",
            thread: "sales-ops",
            job: nil
        ))
    }

    func testSuppressesNotificationForActiveForegroundThread() {
        let m = makeMessage(thread: "support", text: "Here you go.")
        XCTAssertNil(LocalNotification.from(
            message: m,
            isAppActive: true,
            activeRoute: .thread("support"),
            driveAgent: nil
        ))
    }

    func testNotifiesForDifferentThreadWhileAppIsActive() {
        let m = makeMessage(id: 55, thread: "alerts", text: "Build finished.")
        let note = LocalNotification.from(
            message: m,
            isAppActive: true,
            activeRoute: .thread("support"),
            driveAgent: nil
        )
        XCTAssertEqual(note?.id, "msg-55")
        XCTAssertEqual(note?.title, "Alerts")
        XCTAssertEqual(note?.body, "Build finished.")
    }

    func testSuppressesActiveDriveModeThread() {
        let m = makeMessage(thread: "support", text: "Spoken aloud.")
        XCTAssertNil(LocalNotification.from(
            message: m,
            isAppActive: false,
            activeRoute: nil,
            driveAgent: "support"
        ))
    }

    func testSuppressesUserStreamingAndSystemMessages() {
        XCTAssertNil(LocalNotification.from(
            message: makeMessage(role: .user, text: "Hello"),
            isAppActive: false, activeRoute: nil, driveAgent: nil
        ))
        XCTAssertNil(LocalNotification.from(
            message: makeMessage(text: "Working...", status: .streaming),
            isAppActive: false, activeRoute: nil, driveAgent: nil
        ))
        XCTAssertNil(LocalNotification.from(
            message: makeMessage(role: .system, text: "Started a new conversation."),
            isAppActive: false, activeRoute: nil, driveAgent: nil
        ))
    }

    func testScheduledJobsNotifyOnlyOnFailure() {
        let okJob = makeMessage(id: 70, thread: "alerts", role: .agent, text: "All green", status: .done, job: "daily-check")
        XCTAssertNil(LocalNotification.from(
            message: okJob,
            isAppActive: false, activeRoute: nil, driveAgent: nil
        ))

        let failedJob = makeMessage(id: 71, thread: "alerts", role: .system, text: "Something went wrong: timeout", status: .error, job: "daily-check")
        let note = LocalNotification.from(
            message: failedJob,
            isAppActive: true, activeRoute: .thread("alerts"), driveAgent: nil
        )
        XCTAssertEqual(note, LocalNotification(
            id: "msg-71",
            title: "Alerts · Daily Check failed",
            body: "Something went wrong: timeout",
            thread: "alerts",
            job: "daily-check"
        ))
    }

    func testFileOnlyReplyDescribesAttachments() {
        let one = makeMessage(id: 80, text: "", files: [
            AppFile(id: "f1", name: "report.pdf", mime: "application/pdf", size: 1200)
        ])
        XCTAssertEqual(
            LocalNotification.from(message: one, isAppActive: false, activeRoute: nil, driveAgent: nil)?.body,
            "Sent report.pdf"
        )

        let two = makeMessage(id: 81, text: "", files: [
            AppFile(id: "f1", name: "a.png", mime: "image/png", size: 100),
            AppFile(id: "f2", name: "b.png", mime: "image/png", size: 200),
        ])
        XCTAssertEqual(
            LocalNotification.from(message: two, isAppActive: false, activeRoute: nil, driveAgent: nil)?.body,
            "Sent 2 files"
        )
    }

    func testPlainPreviewTruncatesLongMessagesCleanly() {
        let long = String(repeating: "word ", count: 60)
        let preview = LocalNotification.plainPreview(long, maxLength: 40)
        XCTAssertTrue(preview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(preview.count, 41)
    }

    @MainActor
    func testBadgeUpdateCoalescerSerializesAndAppliesLatestCountLast() async {
        let coalescer = BadgeUpdateCoalescer()
        var applied: [Int] = []
        var firstContinuation: CheckedContinuation<Void, Never>?

        let first = Task {
            await coalescer.submit(3) { count in
                if count == 3 {
                    await withCheckedContinuation { firstContinuation = $0 }
                }
                applied.append(count)
            }
        }

        while firstContinuation == nil { await Task.yield() }

        // While 3 is in flight, submit 1 then 0: intermediate 1 is coalesced
        // and final 0 is guaranteed to run strictly after 3 finishes.
        await coalescer.submit(1) { applied.append($0) }
        await coalescer.submit(0) { applied.append($0) }

        firstContinuation?.resume()
        await first.value

        XCTAssertEqual(applied, [3, 0])
    }
}
