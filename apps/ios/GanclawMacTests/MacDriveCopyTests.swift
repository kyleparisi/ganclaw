import XCTest

final class MacDriveCopyTests: XCTestCase {
    func testPhaseTitlesReflectActiveStateAndMutedPriority() {
        XCTAssertEqual(
            MacDriveCopy.phaseTitle(phase: .listening, muted: false, agent: "support", heardEmpty: true),
            "LISTENING"
        )
        XCTAssertEqual(
            MacDriveCopy.phaseTitle(phase: .listening, muted: false, agent: "support", heardEmpty: false),
            "HEARING YOU"
        )
        XCTAssertEqual(
            MacDriveCopy.phaseTitle(phase: .listening, muted: true, agent: "support", heardEmpty: true),
            "MUTED"
        )
        XCTAssertEqual(
            MacDriveCopy.phaseTitle(phase: .thinking, muted: true, agent: "sales-ops", heardEmpty: true),
            "SALES OPS IS THINKING"
        )
        XCTAssertEqual(
            MacDriveCopy.phaseTitle(phase: .speaking, muted: true, agent: "alerts", heardEmpty: true),
            "ALERTS IS TALKING"
        )
        XCTAssertEqual(
            MacDriveCopy.phaseTitle(phase: .idle, muted: false, agent: nil, heardEmpty: true),
            "READY"
        )
    }

    func testSubtitlesAndDetailsUseDesktopCopy() {
        XCTAssertEqual(
            MacDriveCopy.subtitle(phase: .listening, muted: false),
            "Always listening · just talk"
        )
        XCTAssertEqual(
            MacDriveCopy.subtitle(phase: .listening, muted: true),
            "Mic muted · click Unmute or press Space"
        )
        XCTAssertEqual(
            MacDriveCopy.subtitle(phase: .speaking, muted: false),
            "Your turn when it's done · click Stop to skip"
        )
        XCTAssertEqual(MacDriveCopy.detailsSaved, "Details saved to the thread.")
        XCTAssertFalse(MacDriveCopy.detailsSaved.localizedCaseInsensitiveContains("park"))
    }

    func testAgentButtonLabelIncludesOtherUnreadCount() {
        XCTAssertEqual(MacDriveCopy.agentButtonLabel(agent: "support", otherUnread: 0), "Agent: support")
        XCTAssertEqual(
            MacDriveCopy.agentButtonLabel(agent: "support", otherUnread: 3),
            "Agent: support, 3 unread in other agents"
        )
        XCTAssertEqual(MacDriveCopy.agentButtonLabel(agent: nil, otherUnread: 0), "Agent: none")
    }

    func testAgentMenuEntriesGroupUnreadsWithBadgesAndSeparator() {
        let agents = [
            AgentSummary(name: "sales", state: .idle, lastMessage: nil, needsYou: false, lastReadId: 1, unreadCount: 2),
            AgentSummary(name: "alerts", state: .idle, lastMessage: nil, needsYou: false, lastReadId: 1, unreadCount: 120),
            AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false, lastReadId: 5, unreadCount: 0),
        ]

        XCTAssertEqual(
            MacDriveCopy.agentMenuEntries(for: agents, selected: "support"),
            [
                .agent(name: "sales", title: "Sales", unreadBadge: "2", selected: false),
                .agent(name: "alerts", title: "Alerts", unreadBadge: "99+", selected: false),
                .separator,
                .agent(name: "support", title: "Support", unreadBadge: nil, selected: true),
            ]
        )

        let allRead = [
            AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false, lastReadId: 5, unreadCount: 0),
            AgentSummary(name: "sales", state: .idle, lastMessage: nil, needsYou: false, lastReadId: 5, unreadCount: 0),
        ]
        XCTAssertEqual(
            MacDriveCopy.agentMenuEntries(for: allRead, selected: "support"),
            [
                .agent(name: "support", title: "Support", unreadBadge: nil, selected: true),
                .agent(name: "sales", title: "Sales", unreadBadge: nil, selected: false),
            ]
        )

        let allUnread = [
            AgentSummary(name: "sales", state: .idle, lastMessage: nil, needsYou: false, lastReadId: 1, unreadCount: 4),
        ]
        XCTAssertEqual(
            MacDriveCopy.agentMenuEntries(for: allUnread, selected: "sales"),
            [
                .agent(name: "sales", title: "Sales", unreadBadge: "4", selected: true),
            ]
        )
    }
}
