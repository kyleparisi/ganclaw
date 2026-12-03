import XCTest
@testable import Ganclaw

final class SpeechGateTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_000)

    func testSpeakingSuspendsRecognitionAndDropsDelayedTaskCallbacks() {
        var gate = SpeechGate()
        XCTAssertEqual(gate.beginListening(at: base), .startNow)

        let gen = gate.startTask(at: base)
        XCTAssertNotNil(gen)
        XCTAssertTrue(gate.acceptsTaskCallback(generation: gen!, at: base))

        gate.beginSpeaking()
        XCTAssertTrue(gate.speaking)
        XCTAssertTrue(gate.isSuspended(at: base))
        XCTAssertNil(gate.startTask(at: base), "cannot start a recognition task while speaking")
        XCTAssertFalse(gate.acceptsTaskCallback(generation: gen!, at: base), "delayed callbacks from prior task are dropped")
        XCTAssertFalse(gate.acceptsTaskCallback(generation: gate.taskGeneration, at: base), "no task callback is accepted while speaking")
        XCTAssertEqual(gate.planStart(requestedDelay: 0, at: base), .none)
    }

    func testFinishSpeakingEnforcesCooldownBeforeResuming() {
        var gate = SpeechGate()
        _ = gate.beginListening(at: base)
        gate.beginSpeaking()

        let finished = base.addingTimeInterval(2)
        guard case let .wait(delay, token) = gate.finishSpeaking(at: finished, cooldown: 1.0) else {
            return XCTFail("expected cooldown wait after speaking")
        }
        XCTAssertEqual(delay, 1.0, accuracy: 0.0001)
        XCTAssertFalse(gate.speaking)

        let mid = finished.addingTimeInterval(0.4)
        XCTAssertTrue(gate.isSuspended(at: mid))
        XCTAssertNil(gate.startTask(at: mid), "recognition must stay suspended during audio tail cooldown")

        // Even if the timer fires early, the gate keeps waiting for the remaining cooldown.
        guard case let .wait(remaining, retryToken) = gate.timerFired(token: token, at: mid) else {
            return XCTFail("expected remaining cooldown wait")
        }
        XCTAssertEqual(remaining, 0.6, accuracy: 0.0001)
        XCTAssertNotEqual(retryToken, token)

        let ready = finished.addingTimeInterval(1.0)
        XCTAssertEqual(gate.timerFired(token: retryToken, at: ready), .startNow)
        XCTAssertFalse(gate.isSuspended(at: ready))
        XCTAssertNotNil(gate.startTask(at: ready))
    }

    func testStaleRetryTimerCannotBypassPostSpeechCooldown() {
        var gate = SpeechGate()
        _ = gate.beginListening(at: base)
        guard case let .wait(_, staleToken) = gate.planStart(requestedDelay: 0.25, at: base) else {
            return XCTFail("expected scheduled retry")
        }

        gate.beginSpeaking()
        let finished = base.addingTimeInterval(1)
        guard case let .wait(_, cooldownToken) = gate.finishSpeaking(at: finished, cooldown: 1.0) else {
            return XCTFail("expected cooldown timer")
        }

        let duringCooldown = finished.addingTimeInterval(0.1)
        XCTAssertEqual(gate.timerFired(token: staleToken, at: duringCooldown), .none, "stale timer must not bypass cooldown")
        XCTAssertTrue(gate.isSuspended(at: duringCooldown))
        XCTAssertEqual(gate.timerFired(token: cooldownToken, at: finished.addingTimeInterval(1.0)), .startNow)
    }

    func testResumingListeningDuringSpeakingOrCooldownWaitsForCooldown() {
        var gate = SpeechGate()
        gate.beginSpeaking()

        // User taps Resume while the agent is still speaking.
        XCTAssertEqual(gate.beginListening(at: base), .none)
        XCTAssertNil(gate.startTask(at: base))

        let finished = base.addingTimeInterval(3)
        guard case let .wait(delay, _) = gate.finishSpeaking(at: finished, cooldown: 1.0) else {
            return XCTFail("expected cooldown once speaking finishes")
        }
        XCTAssertEqual(delay, 1.0, accuracy: 0.0001)

        // Mute and unmute again midway through the cooldown.
        gate.stopListening()
        let unmuted = finished.addingTimeInterval(0.3)
        guard case let .wait(remaining, token) = gate.beginListening(at: unmuted) else {
            return XCTFail("expected remaining cooldown wait on unmute")
        }
        XCTAssertEqual(remaining, 0.7, accuracy: 0.0001)
        XCTAssertEqual(gate.timerFired(token: token, at: finished.addingTimeInterval(1.0)), .startNow)
    }

    func testBackToBackUtterancesCancelPriorCooldownAndWaitForFinalUtterance() {
        var gate = SpeechGate()
        _ = gate.beginListening(at: base)
        gate.beginSpeaking()

        let firstEnd = base.addingTimeInterval(2)
        guard case let .wait(_, firstToken) = gate.finishSpeaking(at: firstEnd, cooldown: 1.0) else {
            return XCTFail("expected cooldown after first utterance")
        }

        // Queued announcement starts before the first cooldown finishes.
        gate.beginSpeaking()
        XCTAssertEqual(gate.timerFired(token: firstToken, at: firstEnd.addingTimeInterval(1.0)), .none)

        let secondEnd = base.addingTimeInterval(5)
        guard case let .wait(delay, secondToken) = gate.finishSpeaking(at: secondEnd, cooldown: 1.0) else {
            return XCTFail("expected fresh cooldown after second utterance")
        }
        XCTAssertEqual(delay, 1.0, accuracy: 0.0001)
        XCTAssertEqual(gate.timerFired(token: secondToken, at: secondEnd.addingTimeInterval(1.0)), .startNow)
    }

    func testFinishSpeakingAfterStopListeningDoesNotResume() {
        var gate = SpeechGate()
        _ = gate.beginListening(at: base)
        gate.beginSpeaking()
        gate.stopListening()

        XCTAssertEqual(gate.finishSpeaking(at: base.addingTimeInterval(1), cooldown: 1.0), .none)
        XCTAssertNil(gate.startTask(at: base.addingTimeInterval(5)))
    }

    func testZeroCooldownResumesImmediatelyWhenNoAudioPlayed() {
        var gate = SpeechGate()
        _ = gate.beginListening(at: base)
        gate.beginSpeaking()

        XCTAssertEqual(gate.finishSpeaking(at: base.addingTimeInterval(1), cooldown: 0), .startNow)
        XCTAssertNotNil(gate.startTask(at: base.addingTimeInterval(1)))
    }

    func testCooldownAccountsForRouteAndOutputLatency() {
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: 0, externalRoute: false), SpeechGate.localCooldown, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: 0.05, externalRoute: false), SpeechGate.localCooldown + 0.05, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: 0, externalRoute: true), SpeechGate.externalRouteCooldown, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: 0.3, externalRoute: true), SpeechGate.externalRouteCooldown + 0.3, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: 5.0, externalRoute: true), SpeechGate.maxCooldown, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: -1.0, externalRoute: false), SpeechGate.localCooldown, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: .nan, externalRoute: true), SpeechGate.externalRouteCooldown, accuracy: 0.0001)
        XCTAssertEqual(SpeechGate.cooldown(outputLatency: .infinity, externalRoute: true), SpeechGate.externalRouteCooldown, accuracy: 0.0001)
    }
}

@MainActor
final class DriveModeSelfHearingTests: XCTestCase {
    func testDriveStoreIgnoresRecognitionCallbacksWhileSpeaking() async {
        var onHeard: (@MainActor (String, Bool) -> Void)?
        var speaking = false
        var speakingDone: (@MainActor () -> Void)?
        var platform = Platform.inert
        platform.speech.listen = { onHeard = $0 }
        platform.speech.speak = { _, done in
            speaking = true
            speakingDone = done
        }
        platform.speech.isSpeaking = { speaking }

        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))
        await store.startDrive("support")

        store.send(.driveAnswered("I queued a background worker.", details: false))
        store.repeatLastAnswer()
        XCTAssertEqual(store.state.drive.phase, .speaking)

        // Even if a delayed recognition callback reaches AppStore during TTS, it is ignored.
        onHeard?("I killed a background", false)
        XCTAssertEqual(store.state.drive.phase, .speaking)
        XCTAssertEqual(store.state.drive.heard, "")

        onHeard?("I killed a background", true)
        XCTAssertEqual(store.state.drive.phase, .speaking)
        XCTAssertNil(store.state.drive.lastQuestion)

        // If the engine is still speaking even outside .speaking phase, callbacks stay ignored.
        store.send(.drivePhase(.listening))
        onHeard?("stray echo", false)
        XCTAssertEqual(store.state.drive.heard, "")

        // Once speaking completes, listening resumes normally.
        store.send(.drivePhase(.speaking))
        speaking = false
        speakingDone?()
        XCTAssertEqual(store.state.drive.phase, .listening)

        onHeard?("real follow up", false)
        XCTAssertEqual(store.state.drive.heard, "real follow up")
    }

    func testFakeSpeechSuppressesHearingWhileSpeakingAndResumesAfter() async {
        let fake = FakeSpeech()
        var platform = Platform.inert
        platform.speech = fake.client
        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")
        store.send(.driveAnswered("I queued a background worker.", details: false))
        store.repeatLastAnswer()
        XCTAssertTrue(fake.isSpeaking)
        XCTAssertEqual(store.state.drive.phase, .speaking)

        fake.hear("I killed a background", final: false)
        fake.hear("I killed a background", final: true)
        XCTAssertTrue(fake.isSpeaking, "speech during TTS must not barge in or cut off the reply")
        XCTAssertEqual(store.state.drive.phase, .speaking)
        XCTAssertEqual(store.state.drive.heard, "")
        XCTAssertNil(store.state.drive.lastQuestion)

        fake.finishSpeaking()
        XCTAssertEqual(store.state.drive.phase, .listening)
        fake.hear("thanks", final: false)
        XCTAssertEqual(store.state.drive.heard, "thanks")
    }

    func testStartDriveStopsActiveSpeechBeforeListening() async {
        var events: [String] = []
        var platform = Platform.inert
        platform.speech.stopSpeaking = { events.append("stopSpeaking") }
        platform.speech.requestAccess = { events.append("requestAccess") }
        platform.speech.listen = { _ in events.append("listen") }
        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")

        XCTAssertEqual(events, ["stopSpeaking", "requestAccess", "listen"])
    }

    func testExitingDriveDuringPermissionPromptDoesNotStartListening() async {
        var listened = false
        var idleDisabled = false
        var platform = Platform.inert
        var store: AppStore!
        platform.speech.requestAccess = { store.exitDrive() }
        platform.speech.listen = { _ in listened = true }
        platform.device.setIdleTimerDisabled = { if $0 { idleDisabled = true } }
        store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")

        XCTAssertFalse(listened)
        XCTAssertFalse(idleDisabled)
        XCTAssertFalse(store.state.drive.active)
    }

    func testMutingDuringPermissionPromptSkipsListenButKeepsScreenAwake() async {
        var listened = false
        var idleDisabled: [Bool] = []
        var platform = Platform.inert
        var store: AppStore!
        platform.speech.requestAccess = { store.setDriveMuted(true) }
        platform.speech.listen = { _ in listened = true }
        platform.device.setIdleTimerDisabled = { idleDisabled.append($0) }
        store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")

        XCTAssertFalse(listened)
        XCTAssertEqual(idleDisabled, [true])
        XCTAssertTrue(store.state.drive.active)
        XCTAssertTrue(store.state.drive.muted)
    }

    func testStopDriveSpeakingStopsTTSAndReturnsToListening() async {
        let fake = FakeSpeech()
        var platform = Platform.inert
        platform.speech = fake.client
        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")
        store.send(.driveAnswered("A long spoken reply.", details: false))
        store.repeatLastAnswer()
        XCTAssertTrue(fake.isSpeaking)
        XCTAssertEqual(store.state.drive.phase, .speaking)

        store.stopDriveSpeaking()
        XCTAssertFalse(fake.isSpeaking)
        XCTAssertEqual(store.state.drive.phase, .listening)

        fake.hear("next question", final: false)
        XCTAssertEqual(store.state.drive.heard, "next question")
    }

    func testStopDriveSpeakingRecoversPhaseEvenWithoutSyncDoneCallback() async {
        var stopped = false
        var platform = Platform.inert
        platform.speech.speak = { _, _ in } // never invokes done
        platform.speech.stopSpeaking = { stopped = true }
        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")
        store.send(.driveAnswered("A long spoken reply.", details: false))
        store.repeatLastAnswer()
        XCTAssertEqual(store.state.drive.phase, .speaking)

        store.stopDriveSpeaking()
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.state.drive.phase, .listening)
    }

    func testRepeatLastAnswerIsIgnoredWhenDriveIsInactive() {
        var spoke = false
        var platform = Platform.inert
        platform.speech.speak = { _, done in spoke = true; done() }
        let store = AppStore(platform: platform)
        store.send(.driveAnswered("Earlier reply.", details: false))

        store.repeatLastAnswer()

        XCTAssertFalse(spoke)
    }

    func testFailedSendReturnsToListeningOnlyWhenStillThinking() async throws {
        var onHeard: (@MainActor (String, Bool) -> Void)?
        var platform = Platform.inert
        platform.speech.listen = { onHeard = $0 }
        platform.speech.speak = { _, _ in }
        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))

        await store.startDrive("support")
        // Unpaired store: sendMessage returns nil asynchronously.
        onHeard?("first try", true)
        XCTAssertEqual(store.state.drive.phase, .thinking)
        for _ in 0..<20 where store.state.drive.phase == .thinking {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.state.drive.phase, .listening, "failed send while thinking returns to listening")

        // If the phase moved to .speaking before the failed send finishes, keep .speaking.
        onHeard?("second try", true)
        XCTAssertEqual(store.state.drive.phase, .thinking)
        store.send(.driveAnswered("Update ready.", details: false))
        XCTAssertEqual(store.state.drive.phase, .speaking)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.state.drive.phase, .speaking)
    }
}
