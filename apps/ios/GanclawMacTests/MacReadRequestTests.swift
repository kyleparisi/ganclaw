import XCTest

final class MacReadRequestTests: XCTestCase {
    private func message(_ id: Int64, status: MessageStatus = .done) -> AppMessage {
        AppMessage(id: id, thread: "support", role: .agent, text: "Reply", files: [], actions: [],
                   answer: nil, status: status, job: nil, replyTo: nil, provider: nil,
                   createdAt: .distantPast, updatedAt: .distantPast)
    }

    func testActiveSelectedConversationMarksLatestMessageRead() {
        let request = MacReadRequest(windowActive: true, threadSelected: true, messages: [message(42)],
                                     lastReadID: 20, unreadCount: 1)
        XCTAssertEqual(request.targetID, 42)
    }

    func testInactiveWindowOrOtherConversationDoesNotMarkRead() {
        var request = MacReadRequest(windowActive: false, threadSelected: true, messages: [message(42)],
                                     lastReadID: 20, unreadCount: 1)
        XCTAssertNil(request.targetID)
        request.windowActive = true
        request.threadSelected = false
        XCTAssertNil(request.targetID)
        request.threadSelected = true
        XCTAssertEqual(request.targetID, 42)
    }

    func testEmptyAndAlreadyReadConversationsDoNotRequestUpdates() {
        XCTAssertNil(MacReadRequest(windowActive: true, threadSelected: true, messages: [],
                                    lastReadID: 20, unreadCount: 0).targetID)
        XCTAssertNil(MacReadRequest(windowActive: true, threadSelected: true, messages: [message(20)],
                                    lastReadID: 20, unreadCount: 0).targetID)
    }

    func testStreamingReplyMarksEarlierFinishedMessageAndCompletionMarksReply() {
        let streaming = MacReadRequest(windowActive: true, threadSelected: true,
                                       messages: [message(21), message(42, status: .streaming)],
                                       lastReadID: 20, unreadCount: 1)
        XCTAssertEqual(streaming.targetID, 21)
        let finished = MacReadRequest(windowActive: true, threadSelected: true,
                                      messages: [message(21), message(42)], lastReadID: 21, unreadCount: 1)
        XCTAssertNotEqual(streaming, finished)
        XCTAssertEqual(finished.targetID, 42)
    }

    func testOnlyStreamingMessageDoesNotRequestRead() {
        let request = MacReadRequest(windowActive: true, threadSelected: true,
                                     messages: [message(42, status: .streaming)], lastReadID: 0, unreadCount: 0)
        XCTAssertNil(request.targetID)
    }
}
