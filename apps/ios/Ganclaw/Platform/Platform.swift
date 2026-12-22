import Foundation

// The app's only door to the device. Like the clients in investor-be's
// server (SNSClient, SendGridClient): each client is a struct of closures,
// `.live` binds the real Apple API, and tests build one with stub closures
// inline. Nothing outside Platform/ imports AVFoundation, Speech or
// Security or touches UIPasteboard/UIDevice directly.
//
// Live clients that touch a privacy-sensitive device are built from a
// Capability (Capability.swift) and check it before every use, so a build
// that lacks a declaration fails with a PlatformError instead of the OS
// terminating the app.

@MainActor
struct Platform {
    var speech: SpeechClient
    var realtime: RealtimeClient = .inert
    var recorder: RecorderClient
    var pasteboard: PasteboardClient
    var keychain: KeychainClient
    var notifications: NotificationClient = .inert
    var device: DeviceClient

    static func live(check: CapabilityCheck = .live) -> Platform {
        Platform(
            speech: .live(check: check),
            realtime: .live(check: check),
            recorder: .live(check: check),
            pasteboard: .live,
            keychain: .live,
            notifications: .live(check: check),
            device: .live(check: check)
        )
    }
}

/// Phase reported by an active WebRTC realtime voice session.
enum RealtimePhase: Equatable, Sendable {
    case connecting
    case listening
    case thinking
    case speaking
    case disconnected(String?)
}

/// Live full-duplex WebRTC voice client brokered via Codex realtime v3.
@MainActor
struct RealtimeClient {
    var requestAccess: () async throws -> Void
    var start: (
        _ negotiate: @escaping @MainActor (_ offerSDP: String) async throws -> String,
        _ onPhase: @escaping @MainActor (RealtimePhase) -> Void
    ) async throws -> Void
    var setMuted: (Bool) -> Void
    var interrupt: () -> Void = {}
    var stop: () -> Void
}

/// Drive mode: listen continuously, pause recognition while replies speak so
/// the mic doesn't hear TTS, then resume. `listen` reports the transcript so
/// far, then `final: true` after a pause.
@MainActor
struct SpeechClient {
    var requestAccess: () async throws -> Void
    var listen: (_ onHeard: @escaping @MainActor (_ text: String, _ final: Bool) -> Void) throws -> Void
    var stopListening: () -> Void
    var speak: (_ text: String, _ done: @escaping @MainActor () -> Void) -> Void
    /// Plays pre-synthesized audio bytes (e.g. MP3 from server TTS). Invokes
    /// `done(true)` on completion or cancellation, and `done(false)` if playback
    /// fails synchronously or asynchronously so the caller can fall back to `speak`.
    var playAudio: (_ data: Data, _ done: @escaping @MainActor (_ succeeded: Bool) -> Void) -> Void = { _, done in done(false) }
    var stopSpeaking: () -> Void
    /// Cancels any pending delayed audio-session deactivation so WebRTC can take ownership cleanly.
    var relinquishAudioSession: () -> Void = {}
    var voices: () -> [SpeechVoice] = { [] }
    var loadPreferences: () -> SpeechPreferences = { SpeechPreferences() }
    var savePreferences: (SpeechPreferences) -> Void = { _ in }
    var isSpeaking: () -> Bool
}

/// Voice notes, recorded as AAC.
@MainActor
struct RecorderClient {
    var requestAccess: () async throws -> Void
    var start: () throws -> Void
    /// Stops and returns the recording (nil if under half a second).
    var stop: () -> Data?
    var cancel: () -> Void
    var elapsed: () -> TimeInterval
}

/// Stores the pairing (server + device token).
@MainActor
struct KeychainClient {
    var load: () -> Credentials?
    var save: (Credentials) -> Void
    var clear: () -> Void
}

@MainActor
struct DeviceClient {
    var name: () -> String
    var setIdleTimerDisabled: (Bool) -> Void
    /// Whether the camera can be offered (present, and this build may use it).
    var cameraAvailable: () -> Bool
    /// Whether predictive text is enabled in message composers (persisted locally).
    var loadPredictiveText: () -> Bool = { true }
    var savePredictiveText: (Bool) -> Void = { _ in }
}

// MARK: - Inert clients for tests and previews

extension Platform {
    /// Does nothing and stores nothing; override the parts a test needs,
    /// e.g. `var p = Platform.inert; p.pasteboard.setString = { copied = $0 }`.
    static var inert: Platform {
        Platform(speech: .inert, realtime: .inert, recorder: .inert, pasteboard: .inert, keychain: .inert, device: .inert)
    }
}

extension RealtimeClient {
    static var inert: RealtimeClient {
        RealtimeClient(requestAccess: {}, start: { _, _ in }, setMuted: { _ in }, interrupt: {}, stop: {})
    }
}

extension SpeechClient {
    static var inert: SpeechClient {
        SpeechClient(requestAccess: {}, listen: { _ in }, stopListening: {}, speak: { _, done in done() }, stopSpeaking: {}, isSpeaking: { false })
    }
}

extension RecorderClient {
    static var inert: RecorderClient {
        RecorderClient(requestAccess: {}, start: {}, stop: { nil }, cancel: {}, elapsed: { 0 })
    }
}

extension KeychainClient {
    static var inert: KeychainClient { KeychainClient(load: { nil }, save: { _ in }, clear: {}) }
}

extension DeviceClient {
    static var inert: DeviceClient {
        DeviceClient(name: { "Test device" }, setIdleTimerDisabled: { _ in }, cameraAvailable: { false })
    }
}

/// Permission is requested only from the Notifications setting, after pairing
/// (or once on first paired launch on macOS).
@MainActor
struct NotificationClient {
    var setBadge: (Int) async -> Void = { _ in }
    var enable: () async throws -> Void
    var registerIfAuthorized: () async -> Bool
    /// True when the user turned alerts off for Ganclaw (system prompt or Settings).
    var isDenied: () async -> Bool = { false }
    /// Opens Ganclaw's page in system Settings.
    var openSystemSettings: () -> Void = {}
    /// Delivers a local notification (macOS desktop alerts from live WebSocket events).
    var post: (LocalNotification) async -> Void = { _ in }
    /// Removes delivered notifications for a thread once it has been read.
    var clearThread: (String) async -> Void = { _ in }
    /// True when the app is active in the foreground with a visible main window.
    var isAppActive: () -> Bool = { false }
    /// True on iOS (APNs device token registration); false on macOS (local notifications).
    var usesRemotePush: Bool = true
    var observe: (@escaping @MainActor (String) -> Void, @escaping @MainActor (String) -> Void, @escaping @MainActor (String) -> Void) -> Void
    static var inert: NotificationClient {
        NotificationClient(enable: {}, registerIfAuthorized: { false }, observe: { _, _, _ in })
    }
}
