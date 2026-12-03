import Foundation
import XCTest
@testable import Ganclaw

private final class TTSMockProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.handler?(request) ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func readBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while stream.hasBytesAvailable {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n <= 0 { break }
        data.append(buffer, count: n)
    }
    return data
}

final class TTSModelAndAPITests: XCTestCase {
    func testSpeechPreferencesDecodesLegacyPayloadWithoutUseServerTTS() throws {
        let legacy = Data(#"{"voiceID":"ava","speed":1.15}"#.utf8)
        let decoded = try JSONDecoder().decode(SpeechPreferences.self, from: legacy)
        XCTAssertEqual(decoded.voiceID, "ava")
        XCTAssertEqual(decoded.speed, 1.15, accuracy: 0.0001)
        XCTAssertTrue(decoded.useServerTTS)

        let explicitOff = try JSONEncoder().encode(SpeechPreferences(voiceID: "ava", speed: 1.0, useServerTTS: false))
        let roundTripped = try JSONDecoder().decode(SpeechPreferences.self, from: explicitOff)
        XCTAssertFalse(roundTripped.useServerTTS)
    }

    func testAppStateTracksServerTTSCapabilityAndResetsOnUnpair() {
        var state = AppState()
        state.apply(.speechPreferences(SpeechPreferences(voiceID: "ava", speed: 1.1, useServerTTS: false)))
        XCTAssertFalse(state.serverTTSAvailable)

        state.apply(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        XCTAssertTrue(state.serverTTSAvailable)

        state.apply(.unpaired(reason: nil))
        XCTAssertFalse(state.serverTTSAvailable)
        XCTAssertFalse(state.speechPreferences.useServerTTS, "user preference survives unpair")
    }

    func testMeEndpointDecodesCapabilities() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TTSMockProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://example.com")!, token: "tok", session: URLSession(configuration: config))

        TTSMockProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/app/v1/me")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            return (200, Data(#"{"device":{"id":"d1","name":"Phone"},"capabilities":{"tts":true}}"#.utf8))
        }
        defer { TTSMockProtocol.handler = nil }

        let result = try await api.me()
        XCTAssertEqual(result.device.id, "d1")
        XCTAssertEqual(result.capabilities?.tts, true)
    }

    func testSynthesizeSpeechSendsTextAndReturnsAudio() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TTSMockProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://example.com")!, token: "tok", session: URLSession(configuration: config))
        let expectedAudio = Data([0x49, 0x44, 0x33, 0x01, 0x02])

        TTSMockProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/app/v1/tts")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "audio/mpeg")
            let body = try? JSONSerialization.jsonObject(with: readBody(request)) as? [String: String]
            XCTAssertEqual(body?["text"], "Deploy finished.")
            return (200, expectedAudio)
        }
        defer { TTSMockProtocol.handler = nil }

        let audio = try await api.synthesizeSpeech(text: "Deploy finished.")
        XCTAssertEqual(audio, expectedAudio)
    }

    func testSynthesizeSpeechSurfacesQuotaErrorCode() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TTSMockProtocol.self]
        let api = APIClient(baseURL: URL(string: "https://example.com")!, token: "tok", session: URLSession(configuration: config))

        TTSMockProtocol.handler = { _ in
            (429, Data(#"{"ok":false,"error":{"code":"tts_quota_exceeded","message":"TTS quota exceeded"}}"#.utf8))
        }
        defer { TTSMockProtocol.handler = nil }

        do {
            _ = try await api.synthesizeSpeech(text: "Hello")
            XCTFail("Expected quota error")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 429)
            XCTAssertEqual(error.code, "tts_quota_exceeded")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

@MainActor
final class AppStoreTTSTests: XCTestCase {
    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testUsesServerTTSWhenAvailableAndEnabled() async {
        var platform = Platform.inert
        var played: [Data] = []
        var onDeviceSpoken: [String] = []
        platform.speech.playAudio = { data, done in
            played.append(data)
            done(true)
        }
        platform.speech.speak = { text, done in
            onDeviceSpoken.append(text)
            done()
        }
        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        var requestedTexts: [String] = []
        let clip = Data([0x49, 0x44, 0x33])
        store.synthesizeTTS = { text in
            requestedTexts.append(text)
            return clip
        }

        store.previewVoice()
        await waitUntil { !played.isEmpty }

        XCTAssertEqual(requestedTexts, ["Hello. This is how your agent replies will sound."])
        XCTAssertEqual(played, [clip])
        XCTAssertTrue(onDeviceSpoken.isEmpty)
    }

    func testSkipsServerTTSWhenUnconfiguredOrDisabledInPreferences() {
        var platform = Platform.inert
        var onDeviceSpoken: [String] = []
        platform.speech.speak = { text, done in
            onDeviceSpoken.append(text)
            done()
        }
        let store = AppStore(platform: platform)
        var synthesisCalls = 0
        store.synthesizeTTS = { _ in
            synthesisCalls += 1
            return Data([1, 2, 3])
        }

        // Unconfigured on server: should not attempt network TTS.
        store.previewVoice()
        XCTAssertEqual(synthesisCalls, 0)
        XCTAssertEqual(onDeviceSpoken.count, 1)

        // Configured on server, but disabled by user preference.
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        store.setSpeechPreferences(SpeechPreferences(voiceID: "", speed: 1.05, useServerTTS: false))
        store.previewVoice()
        XCTAssertEqual(synthesisCalls, 0)
        XCTAssertEqual(onDeviceSpoken.count, 2)
    }

    func testFallsBackSilentlyToOnDeviceOnFailureAndBacksOffQuota() async {
        var platform = Platform.inert
        var onDeviceSpoken: [String] = []
        platform.speech.speak = { text, done in
            onDeviceSpoken.append(text)
            done()
        }
        let store = AppStore(platform: platform)
        store.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        var synthesisCalls = 0
        store.synthesizeTTS = { _ in
            synthesisCalls += 1
            throw APIError(status: 429, code: "tts_quota_exceeded", message: "TTS quota exceeded")
        }

        store.send(.driveStart("support"))
        store.send(.driveAnswered("First reply", details: false))
        store.repeatLastAnswer()
        await waitUntil { onDeviceSpoken.count == 1 }
        XCTAssertEqual(synthesisCalls, 1)
        XCTAssertEqual(onDeviceSpoken, ["First reply"])
        XCTAssertEqual(store.state.drive.phase, .listening)

        // Second reply during quota backoff skips network and uses on-device directly.
        store.repeatLastAnswer()
        XCTAssertEqual(synthesisCalls, 1)
        XCTAssertEqual(onDeviceSpoken, ["First reply", "First reply"])
        XCTAssertNil(store.state.banner, "TTS fallback must stay silent")
    }

    func testFallsBackToOnDeviceWhenAudioPlaybackFailsSynchronouslyOrAsynchronously() async {
        var platform = Platform.inert
        var onDeviceSpoken: [String] = []
        platform.speech.playAudio = { _, done in done(false) }
        platform.speech.speak = { text, done in
            onDeviceSpoken.append(text)
            done()
        }
        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        store.synthesizeTTS = { _ in Data([0x00, 0x01]) }

        store.previewVoice()
        await waitUntil { onDeviceSpoken.count == 1 }
        XCTAssertEqual(onDeviceSpoken, ["Hello. This is how your agent replies will sound."])

        // Async playback failure (e.g. pending play() returns false or decode error mid-clip).
        var asyncPlatform = Platform.inert
        var asyncSpoken: [String] = []
        asyncPlatform.speech.playAudio = { _, done in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000)
                done(false)
            }
        }
        asyncPlatform.speech.speak = { text, done in
            asyncSpoken.append(text)
            done()
        }
        let asyncStore = AppStore(platform: asyncPlatform)
        asyncStore.send(.agentsLoaded([AgentSummary(name: "support", state: .idle, lastMessage: nil, needsYou: false)]))
        asyncStore.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        asyncStore.synthesizeTTS = { _ in Data([0x49, 0x44, 0x33]) }
        asyncStore.send(.driveStart("support"))
        asyncStore.send(.driveAnswered("Async fallback test", details: false))

        asyncStore.repeatLastAnswer()
        await waitUntil { asyncSpoken.count == 1 }
        XCTAssertEqual(asyncSpoken, ["Async fallback test"])
        XCTAssertEqual(asyncStore.state.drive.phase, .listening)
    }

    func testStopSpeakingCancelsInFlightServerTTS() async {
        var platform = Platform.inert
        var played = 0
        var spoken = 0
        platform.speech.playAudio = { _, done in played += 1; done(true) }
        platform.speech.speak = { _, done in spoken += 1; done() }
        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        store.synthesizeTTS = { _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return Data([0x49, 0x44, 0x33])
        }

        store.previewVoice()
        store.stopSpeaking()
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(played, 0)
        XCTAssertEqual(spoken, 0)
    }

    func testStaleRefreshDoesNotOverwriteNewServerCapabilities() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TTSMockProtocol.self]
        let session = URLSession(configuration: config)
        let oldMeGate = DispatchGroup()
        oldMeGate.enter()
        var gateOpen = false
        let openGate = {
            if !gateOpen {
                gateOpen = true
                oldMeGate.leave()
            }
        }

        TTSMockProtocol.handler = { request in
            let host = request.url?.host ?? ""
            let path = request.url?.path ?? ""
            if host == "old.example.com", path == "/app/v1/me" {
                _ = oldMeGate.wait(timeout: .now() + 2)
                return (200, Data(#"{"device":{"id":"d1","name":"Phone"},"capabilities":{"tts":true}}"#.utf8))
            }
            switch path {
            case "/app/v1/agents": return (200, Data(#"{"agents":[]}"#.utf8))
            case "/app/v1/jobs": return (200, Data(#"{"jobs":[]}"#.utf8))
            case "/app/v1/runs": return (200, Data(#"{"runs":[]}"#.utf8))
            case "/app/v1/commands": return (200, Data(#"{"commands":[]}"#.utf8))
            case "/app/v1/me": return (200, Data(#"{"device":{"id":"d2","name":"Phone"},"capabilities":{"tts":false}}"#.utf8))
            default: return (404, Data())
            }
        }
        defer {
            openGate()
            TTSMockProtocol.handler = nil
        }

        let store = AppStore(platform: .inert)
        store.makeClient = { APIClient(baseURL: $0, token: $1, session: session) }
        store.connect(Credentials(server: URL(string: "https://old.example.com")!, token: "old-tok", deviceName: "Phone"))
        let oldRefresh = Task { await store.refresh() }
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Switch to a server without TTS before the old server's /me completes.
        store.connect(Credentials(server: URL(string: "https://new.example.com")!, token: "new-tok", deviceName: "Phone"))
        await store.refresh()
        openGate()
        await oldRefresh.value
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(store.state.serverTTSAvailable)
        store.unpair(reason: "")
    }

    func testServerSwitchDuringSetBadgeDoesNotApplyStaleRefreshData() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TTSMockProtocol.self]
        let session = URLSession(configuration: config)

        TTSMockProtocol.handler = { request in
            let host = request.url?.host ?? ""
            let path = request.url?.path ?? ""
            switch path {
            case "/app/v1/agents": return (200, Data(#"{"agents":[]}"#.utf8))
            case "/app/v1/jobs": return (200, Data(#"{"jobs":[]}"#.utf8))
            case "/app/v1/runs": return (200, Data(#"{"runs":[]}"#.utf8))
            case "/app/v1/commands": return (200, Data(#"{"commands":[]}"#.utf8))
            case "/app/v1/me":
                let tts = host == "old.example.com" ? "true" : "false"
                return (200, Data(#"{"device":{"id":"d1","name":"Phone"},"capabilities":{"tts":\#(tts)}}"#.utf8))
            default: return (404, Data())
            }
        }
        defer { TTSMockProtocol.handler = nil }

        var badgeContinuation: CheckedContinuation<Void, Never>?
        var suspended = false
        var platform = Platform.inert
        platform.notifications.setBadge = { _ in
            if !suspended {
                suspended = true
                await withCheckedContinuation { badgeContinuation = $0 }
            }
        }

        let store = AppStore(platform: platform)
        store.makeClient = { APIClient(baseURL: $0, token: $1, session: session) }
        store.connect(Credentials(server: URL(string: "https://old.example.com")!, token: "old-tok", deviceName: "Phone"))
        let oldRefresh = Task { await store.refresh() }
        await waitUntil { badgeContinuation != nil }

        // Switch servers while oldRefresh is suspended inside setBadge.
        store.connect(Credentials(server: URL(string: "https://new.example.com")!, token: "new-tok", deviceName: "Phone"))
        await store.refresh()
        XCTAssertFalse(store.state.serverTTSAvailable)

        badgeContinuation?.resume()
        await oldRefresh.value
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(store.state.serverTTSAvailable)
        store.unpair(reason: "")
    }

    func testChoosingOnDeviceVoiceAuditionsOnDeviceEvenWhenServerTTSEnabled() {
        var platform = Platform.inert
        var spoken = 0
        platform.speech.speak = { _, done in spoken += 1; done() }
        let store = AppStore(platform: platform)
        store.send(.serverCapabilitiesLoaded(ServerCapabilities(tts: true)))
        var synthesisCalls = 0
        store.synthesizeTTS = { _ in
            synthesisCalls += 1
            return Data([0x49, 0x44, 0x33])
        }

        store.chooseVoice("ava")
        XCTAssertEqual(synthesisCalls, 0)
        XCTAssertEqual(spoken, 1)
    }
}
