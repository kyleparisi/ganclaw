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
            "PAUSED"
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
            "Mic paused · click Resume or press Space"
        )
        XCTAssertEqual(
            MacDriveCopy.subtitle(phase: .speaking, muted: false),
            "Your turn when it's done · click Stop to skip"
        )
        XCTAssertEqual(MacDriveCopy.detailsSaved, "Details saved to the thread.")
        XCTAssertFalse(MacDriveCopy.detailsSaved.localizedCaseInsensitiveContains("park"))
    }
}
