import AVFoundation
import Foundation
import Speech

/// On-device Apple Speech (Neural Engine) single-utterance recognizer for instant
/// zero-cost local voice commands (~400 ms end-of-speech silence detection).
/// Uses a generation token across permission awaits so concurrent starts or stops
/// can never leave an orphaned AVAudioEngine tap running.
@MainActor
final class LocalVoiceRecognizer {
    private var generation: UInt64 = 0
    private var recognizer: SFSpeechRecognizer?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var latestTranscript = ""
    private var isActive = false
    private var onFinalCallback: ((String) -> Void)?

    var isListening: Bool { isActive }

    func start(
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        stop(commit: false)
        generation &+= 1
        let gen = generation

        Task { @MainActor [weak self] in
            guard let self, self.generation == gen else { return }
            let micOK = await Self.requestMicAuth()
            guard self.generation == gen else { return }
            guard micOK else {
                onError("Microphone permission denied in System Settings")
                return
            }
            let speechOK = await Self.requestSpeechAuth()
            guard self.generation == gen else { return }
            guard speechOK else {
                onError("Speech Recognition permission denied in System Settings")
                return
            }
            guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer(),
                  rec.isAvailable else {
                onError("On-device Speech recognizer is unavailable")
                return
            }
            // Refuse to silently send mic audio to Apple's cloud servers if on-device recognition isn't available.
            guard rec.supportsOnDeviceRecognition else {
                onError("On-device Speech Recognition model is not downloaded on this Mac")
                return
            }

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            req.requiresOnDeviceRecognition = true

            let eng = AVAudioEngine()
            let input = eng.inputNode
            let fmt = input.outputFormat(forBus: 0)
            guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
                onError("Microphone input is unavailable")
                return
            }

            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buffer, _ in
                req.append(buffer)
            }

            do {
                eng.prepare()
                try eng.start()
            } catch {
                input.removeTap(onBus: 0)
                onError("Failed to start microphone: \(error.localizedDescription)")
                return
            }

            guard self.generation == gen else {
                input.removeTap(onBus: 0)
                eng.stop()
                return
            }

            self.recognizer = rec
            self.engine = eng
            self.request = req
            self.latestTranscript = ""
            self.isActive = true
            self.onFinalCallback = onFinal

            self.task = rec.recognitionTask(with: req) { [weak self] result, err in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == gen, self.isActive else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            self.latestTranscript = text
                            onPartial(text)
                            self.scheduleSilenceCommit(gen: gen)
                        }
                        if result.isFinal {
                            self.stop(commit: true)
                            return
                        }
                    }
                    if let err {
                        let msg = err.localizedDescription
                        let hadText = !self.latestTranscript.isEmpty
                        self.stop(commit: hadText)
                        if !hadText {
                            onError(msg)
                        }
                    }
                }
            }
        }
    }

    func stop(commit: Bool) {
        generation &+= 1
        let shouldCommit = commit && isActive
        let text = latestTranscript
        let cb = onFinalCallback

        isActive = false
        silenceTimer?.invalidate()
        silenceTimer = nil
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        recognizer = nil
        latestTranscript = ""
        onFinalCallback = nil

        if shouldCommit, !text.isEmpty {
            cb?(text)
        }
    }

    private func scheduleSilenceCommit(gen: UInt64) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.40, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.stop(commit: true)
            }
        }
    }

    private static func requestMicAuth() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    private static func requestSpeechAuth() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status == .authorized)
                }
            }
        default:
            return false
        }
    }
}
