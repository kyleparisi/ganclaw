import AVFoundation
import Foundation
import WebRTC

extension RealtimeClient {
    static func live(check: CapabilityCheck) -> RealtimeClient {
        let engine = LiveRealtime(check: check)
        return RealtimeClient(
            requestAccess: { try await engine.requestAccess() },
            start: { negotiate, onPhase in try await engine.start(negotiate: negotiate, onPhase: onPhase) },
            setMuted: { engine.setMuted($0) },
            interrupt: { engine.interrupt() },
            stop: { engine.stop() }
        )
    }
}

enum RealtimeError: LocalizedError {
    case peerConnectionFailed
    case missingLocalSDP
    case cancelled

    var errorDescription: String? {
        switch self {
        case .peerConnectionFailed: return "Could not initialize WebRTC audio connection."
        case .missingLocalSDP: return "Could not generate WebRTC offer."
        case .cancelled: return "Voice session was cancelled."
        }
    }
}

/// Manages one full-duplex WebRTC audio + `oai-events` DataChannel connection
/// directly to OpenAI's realtime edge, using SDP negotiated via ganclaw.
@MainActor
private final class LiveRealtime: NSObject {
    private static var sslInitialized = false

    private let check: CapabilityCheck
    private lazy var factory: RTCPeerConnectionFactory = {
        if !Self.sslInitialized {
            RTCInitializeSSL()
            Self.sslInitialized = true
        }
        return RTCPeerConnectionFactory()
    }()

    private var peerConnection: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var dataChannel: RTCDataChannel?
    private var bridge: PeerBridge?
    private var onPhase: ((RealtimePhase) -> Void)?
    private var muted = false
    private var audioSessionActive = false
    private var sessionToken = 0
    private var gatheringContinuation: CheckedContinuation<Void, Never>?

    init(check: CapabilityCheck) {
        self.check = check
        super.init()
    }

    func requestAccess() async throws {
        try check.require(.microphone)
        guard await AVAudioApplication.requestRecordPermission() else {
            throw PlatformError.denied(.microphone)
        }
    }

    func start(
        negotiate: @escaping @MainActor (_ offerSDP: String) async throws -> String,
        onPhase: @escaping @MainActor (RealtimePhase) -> Void
    ) async throws {
        stop()
        sessionToken += 1
        let token = sessionToken
        self.onPhase = onPhase
        onPhase(.connecting)

        #if os(iOS)
        try configureAudioSession(active: true)
        #endif

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherOnce

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let bridge = PeerBridge(
            onGatheringComplete: { [weak self] in
                Task { @MainActor in
                    guard let self, self.sessionToken == token else { return }
                    self.resumeGathering()
                }
            },
            onICEState: { [weak self] state in
                Task { @MainActor in
                    guard let self, self.sessionToken == token else { return }
                    self.handleICEState(state)
                }
            },
            onDataMessage: { [weak self] data in
                Task { @MainActor in
                    guard let self, self.sessionToken == token else { return }
                    self.handleServerEvent(data)
                }
            }
        )

        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: bridge) else {
            cleanupSession()
            throw RealtimeError.peerConnectionFailed
        }

        let audioConstraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: [
                "googEchoCancellation": "true",
                "googAutoGainControl": "true",
                "googNoiseSuppression": "true",
                "googHighpassFilter": "true",
            ]
        )
        let source = factory.audioSource(with: audioConstraints)
        let track = factory.audioTrack(with: source, trackId: "ganclaw-mic")
        track.isEnabled = !muted
        pc.add(track, streamIds: ["ganclaw-audio"])

        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        let dc = pc.dataChannel(forLabel: "oai-events", configuration: dcConfig)
        dc?.delegate = bridge

        self.bridge = bridge
        self.peerConnection = pc
        self.audioTrack = track
        self.dataChannel = dc

        do {
            let offerConstraints = RTCMediaConstraints(
                mandatoryConstraints: [
                    kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
                    kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse,
                ],
                optionalConstraints: nil
            )
            let offer = try await createOffer(pc: pc, constraints: offerConstraints)
            guard sessionToken == token else { throw RealtimeError.cancelled }

            try await setLocalDescription(pc: pc, sdp: offer)
            guard sessionToken == token else { throw RealtimeError.cancelled }

            await waitForICEGathering(pc: pc, timeoutSeconds: 0.9)
            guard sessionToken == token else { throw RealtimeError.cancelled }

            guard let localSDP = pc.localDescription?.sdp, !localSDP.isEmpty else {
                throw RealtimeError.missingLocalSDP
            }

            let answerSDP = try await negotiate(localSDP)
            guard sessionToken == token else { throw RealtimeError.cancelled }

            let answer = RTCSessionDescription(type: .answer, sdp: answerSDP)
            try await setRemoteDescription(pc: pc, sdp: answer)
            guard sessionToken == token else { throw RealtimeError.cancelled }
        } catch {
            if sessionToken == token {
                cleanupSession()
            }
            throw error
        }
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        audioTrack?.isEnabled = !muted
    }

    func interrupt() {
        sendEvent(["type": "response.cancel"])
        sendEvent(["type": "output_audio_buffer.clear"])
        onPhase?(.listening)
    }

    func stop() {
        sessionToken += 1
        onPhase = nil
        resumeGathering()
        cleanupSession()
    }

    private func cleanupSession() {
        dataChannel?.delegate = nil
        dataChannel?.close()
        dataChannel = nil

        audioTrack?.isEnabled = false
        audioTrack = nil

        peerConnection?.delegate = nil
        peerConnection?.close()
        peerConnection = nil
        bridge = nil

        #if os(iOS)
        try? configureAudioSession(active: false)
        #endif
    }

    private func sendEvent(_ payload: [String: Any]) {
        guard let dc = dataChannel, dc.readyState == .open,
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        dc.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    private func handleICEState(_ state: RTCIceConnectionState) {
        switch state {
        case .connected, .completed:
            onPhase?(.listening)
        case .failed:
            onPhase?(.disconnected("Live voice connection failed."))
        case .closed:
            onPhase?(.disconnected(nil))
        default:
            break
        }
    }

    private func handleServerEvent(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "input_audio_buffer.speech_started":
            onPhase?(.listening)
        case "input_audio_buffer.speech_stopped", "input_audio_buffer.committed":
            onPhase?(.thinking)
        case "output_audio_buffer.started", "response.audio.delta", "response.output_audio.delta":
            onPhase?(.speaking)
        case "output_audio_buffer.stopped", "output_audio_buffer.cleared",
             "response.audio.done", "response.output_audio.done", "response.done":
            onPhase?(.listening)
        default:
            break
        }
    }

    private func resumeGathering() {
        if let cont = gatheringContinuation {
            gatheringContinuation = nil
            cont.resume()
        }
    }

    private func waitForICEGathering(pc: RTCPeerConnection, timeoutSeconds: Double) async {
        if pc.iceGatheringState == .complete { return }
        let token = sessionToken
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.gatheringContinuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, self.sessionToken == token else { return }
                self.resumeGathering()
            }
        }
    }

    private func createOffer(pc: RTCPeerConnection, constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { cont in
            pc.offer(for: constraints) { sdp, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let sdp {
                    cont.resume(returning: sdp)
                } else {
                    cont.resume(throwing: RealtimeError.missingLocalSDP)
                }
            }
        }
    }

    private func setLocalDescription(pc: RTCPeerConnection, sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(sdp) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
    }

    private func setRemoteDescription(pc: RTCPeerConnection, sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(sdp) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
    }

    #if os(iOS)
    private func configureAudioSession(active: Bool) throws {
        if active {
            let webRTCConfig = RTCAudioSessionConfiguration()
            webRTCConfig.category = AVAudioSession.Category.playAndRecord.rawValue
            webRTCConfig.categoryOptions = [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            webRTCConfig.mode = AVAudioSession.Mode.voiceChat.rawValue
            RTCAudioSessionConfiguration.setWebRTC(webRTCConfig)

            let session = RTCAudioSession.sharedInstance()
            session.lockForConfiguration()
            defer { session.unlockForConfiguration() }
            try session.setCategory(
                AVAudioSession.Category.playAndRecord,
                with: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            )
            try session.setMode(AVAudioSession.Mode.voiceChat)
            if !audioSessionActive {
                try session.setActive(true)
                audioSessionActive = true
            }
        } else {
            guard audioSessionActive else { return }
            audioSessionActive = false
            let session = RTCAudioSession.sharedInstance()
            session.lockForConfiguration()
            defer { session.unlockForConfiguration() }
            try session.setActive(false)
        }
    }
    #endif
}

private final class PeerBridge: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private let onGatheringComplete: @Sendable () -> Void
    private let onICEState: @Sendable (RTCIceConnectionState) -> Void
    private let onDataMessage: @Sendable (Data) -> Void

    init(
        onGatheringComplete: @escaping @Sendable () -> Void,
        onICEState: @escaping @Sendable (RTCIceConnectionState) -> Void,
        onDataMessage: @escaping @Sendable (Data) -> Void
    ) {
        self.onGatheringComplete = onGatheringComplete
        self.onICEState = onICEState
        self.onDataMessage = onDataMessage
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        onICEState(newState)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { onGatheringComplete() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        onDataMessage(buffer.data)
    }
}
