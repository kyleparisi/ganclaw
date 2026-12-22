import XCTest
@testable import Ganclaw

@MainActor
final class RealtimeVoiceTests: XCTestCase {
    func testDriveStartsLiveRealtimeAndDoesNotDoubleSpeakSavedReplies() async {
        var startedOffer = ""
        var negotiatedAnswer = ""
        var mutedValues: [Bool] = []
        var interrupted = 0
        var stoppedClient = 0
        var localSpeakCalls = 0
        var relinquishedAudio = 0
        var phaseCallback: ((RealtimePhase) -> Void)?

        let stopExp = expectation(description: "server notified on exit")
        var stoppedServerSession: String?

        var platform = Platform.inert
        platform.speech.speak = { _, done in
            localSpeakCalls += 1
            done()
        }
        platform.speech.relinquishAudioSession = { relinquishedAudio += 1 }
        platform.realtime = RealtimeClient(
            requestAccess: {},
            start: { negotiate, onPhase in
                phaseCallback = onPhase
                startedOffer = "v=0\r\nclient-offer"
                negotiatedAnswer = try await negotiate(startedOffer)
                onPhase(.listening)
            },
            setMuted: { mutedValues.append($0) },
            interrupt: { interrupted += 1 },
            stop: { stoppedClient += 1 }
        )

        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: false, realtime: true)))
        store.startRealtimeSession = { agent, sdp, short in
            XCTAssertEqual(agent, "support")
            XCTAssertEqual(sdp, "v=0\r\nclient-offer")
            XCTAssertTrue(short)
            return RealtimeStartResponse(sessionId: "rt-1", sdp: "v=0\r\nserver-answer", voice: "marin")
        }
        store.stopRealtimeSession = { _, sid in
            stoppedServerSession = sid
            stopExp.fulfill()
        }

        await store.startDrive("support")

        XCTAssertTrue(store.state.drive.active)
        XCTAssertTrue(store.state.drive.liveRealtime)
        XCTAssertEqual(store.state.drive.realtimeSessionID, "rt-1")
        XCTAssertEqual(negotiatedAnswer, "v=0\r\nserver-answer")
        XCTAssertEqual(store.state.drive.phase, .listening)
        XCTAssertEqual(relinquishedAudio, 1)

        // Phase transitions from WebRTC oai-events.
        phaseCallback?(.speaking)
        XCTAssertEqual(store.state.drive.phase, .speaking)

        // Stop speaking sends barge-in interrupt instead of local TTS stop.
        store.stopDriveSpeaking()
        XCTAssertEqual(interrupted, 1)

        // Mute toggles WebRTC mic track directly.
        store.setDriveMuted(true)
        XCTAssertEqual(mutedValues.last, true)

        // Live transcripts update DriveState, and saved reply messages do not trigger local TTS.
        store.handle(event: ServerEvent(
            type: "realtime",
            thread: "support",
            realtime: RealtimeServerEvent(kind: "transcript_done", sessionId: "rt-1", role: "user", text: "Open Notes")
        ))
        XCTAssertEqual(store.state.drive.lastQuestion, "Open Notes")

        store.handle(event: ServerEvent(
            type: "message",
            message: AppMessage(id: 50, thread: "support", role: .agent, text: "Opening Notes on your Mac.", files: [], actions: [], status: .done, createdAt: Date(), updatedAt: Date())
        ))
        XCTAssertEqual(localSpeakCalls, 0)

        // Exit cleanly tears down local WebRTC and notifies the server with exact session ID.
        store.exitDrive()
        await fulfillment(of: [stopExp], timeout: 2)
        XCTAssertFalse(store.state.drive.active)
        XCTAssertFalse(store.state.drive.liveRealtime)
        XCTAssertEqual(stoppedClient, 1)
        XCTAssertEqual(stoppedServerSession, "rt-1")
    }

    func testDriveFallsBackToClassicWithoutStoppingOtherDeviceOnStartupFailure() async {
        var classicListened = false
        var serverStopCalls = 0
        var platform = Platform.inert
        platform.realtime = RealtimeClient(
            requestAccess: {},
            start: { negotiate, _ in
                _ = try await negotiate("v=0\r\noffer")
            },
            setMuted: { _ in },
            interrupt: {},
            stop: {}
        )
        platform.speech.listen = { _ in classicListened = true }

        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: false, realtime: true)))
        store.startRealtimeSession = { _, _, _ in
            throw APIError(status: 503, code: "realtime_unavailable", message: "codex unavailable")
        }
        store.stopRealtimeSession = { _, _ in serverStopCalls += 1 }

        await store.startDrive("support")

        XCTAssertTrue(store.state.drive.active)
        XCTAssertFalse(store.state.drive.liveRealtime)
        XCTAssertTrue(classicListened)
        XCTAssertEqual(serverStopCalls, 0)
    }

    func testStaleClosedEventDuringNegotiationDoesNotKillNewSession() async {
        var negotiateCont: CheckedContinuation<RealtimeStartResponse, Error>?
        var platform = Platform.inert
        platform.realtime = RealtimeClient(
            requestAccess: {},
            start: { negotiate, onPhase in
                _ = try await negotiate("v=0\r\noffer")
                onPhase(.listening)
            },
            setMuted: { _ in },
            interrupt: {},
            stop: {}
        )

        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: false, realtime: true)))
        store.startRealtimeSession = { _, _, _ in
            try await withCheckedThrowingContinuation { cont in
                negotiateCont = cont
            }
        }

        let startTask = Task { await store.startDrive("support") }
        while negotiateCont == nil { await Task.yield() }

        // A stale closed event from an older session arrives while sessionID is still nil.
        store.handle(event: ServerEvent(
            type: "realtime",
            thread: "support",
            realtime: RealtimeServerEvent(kind: "closed", sessionId: "rt-old", reason: "stopped")
        ))
        XCTAssertTrue(store.state.drive.liveRealtime)

        negotiateCont?.resume(returning: RealtimeStartResponse(sessionId: "rt-new", sdp: "v=0\r\nanswer", voice: "marin"))
        await startTask.value

        XCTAssertTrue(store.state.drive.liveRealtime)
        XCTAssertEqual(store.state.drive.realtimeSessionID, "rt-new")
    }

    func testMidSessionDisconnectFallsBackToClassicWithoutDoubleSpeaking() async {
        var phaseCallback: ((RealtimePhase) -> Void)?
        var localSpeakCalls = 0
        let classicExp = expectation(description: "fell back to classic listening")

        var platform = Platform.inert
        platform.speech.listen = { _ in classicExp.fulfill() }
        platform.speech.speak = { _, done in
            localSpeakCalls += 1
            done()
        }
        platform.realtime = RealtimeClient(
            requestAccess: {},
            start: { negotiate, onPhase in
                phaseCallback = onPhase
                _ = try await negotiate("v=0\r\noffer")
                onPhase(.listening)
            },
            setMuted: { _ in },
            interrupt: {},
            stop: {}
        )

        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: false, realtime: true)))
        store.startRealtimeSession = { _, _, _ in
            RealtimeStartResponse(sessionId: "rt-mid", sdp: "v=0\r\nanswer", voice: "marin")
        }

        await store.startDrive("support")
        // User spoke, then WebRTC dropped before assistant transcript arrived.
        store.handle(event: ServerEvent(
            type: "realtime",
            thread: "support",
            realtime: RealtimeServerEvent(kind: "transcript_done", sessionId: "rt-mid", role: "user", text: "Status?")
        ))

        phaseCallback?(.disconnected("Live voice connection failed."))
        await fulfillment(of: [classicExp], timeout: 2)

        XCTAssertFalse(store.state.drive.liveRealtime)
        XCTAssertNil(store.state.drive.lastQuestion)
        // Late persisted reply from the dropped realtime turn must not trigger classic TTS.
        store.handle(event: ServerEvent(
            type: "message",
            message: AppMessage(id: 60, thread: "support", role: .agent, text: "All green.", files: [], actions: [], status: .done, createdAt: Date(), updatedAt: Date())
        ))
        XCTAssertEqual(localSpeakCalls, 0)
    }

    func testSelectDriveAgentWhenInactiveDoesNotStartRealtime() {
        var started = false
        var platform = Platform.inert
        platform.realtime.start = { _, _ in started = true }

        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: false, realtime: true)))
        store.selectDriveAgent("support")

        XCTAssertFalse(started)
        XCTAssertFalse(store.state.drive.liveRealtime)
    }

    func testServerCapabilitiesDecodesMissingRealtimeAsFalse() throws {
        let data = Data("{\"tts\":true}".utf8)
        let cap = try JSON.decoder.decode(ServerCapabilities.self, from: data)
        XCTAssertTrue(cap.tts)
        XCTAssertFalse(cap.realtime)
    }
}
