import AVFoundation
import Foundation
@preconcurrency import Speech

extension SpeechClient {
    static func live(check: CapabilityCheck) -> SpeechClient {
        let engine = LiveSpeech(check: check)
        return SpeechClient(
            requestAccess: { try await engine.requestAccess() },
            listen: { try engine.listen($0) },
            stopListening: { engine.stopListening() },
            speak: { engine.speak($0, done: $1) },
            playAudio: { engine.playAudio($0, done: $1) },
            stopSpeaking: { engine.stopSpeaking() },
            relinquishAudioSession: { engine.relinquishAudioSession() },
            voices: {
                let all = AVSpeechSynthesisVoice.speechVoices()
                    .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
                    .map {
                        SpeechVoice(id: $0.identifier, name: $0.name, language: $0.language,
                                    quality: $0.quality == .premium ? "Premium" : $0.quality == .enhanced ? "Enhanced" : "")
                    }
                return SpeechVoice.choices(all, language: Locale.current.language.languageCode?.identifier ?? "en")
            },
            loadPreferences: { engine.preferences },
            savePreferences: { engine.savePreferences($0) },
            isSpeaking: { engine.isSpeaking }
        )
    }
}

/// Speech recognition with silence detection, plus speech synthesis.
///
/// Every callback from Speech and AVFoundation arrives on a background
/// queue, so each is a @Sendable closure that hops to the main actor
/// explicitly; none may inherit this class's isolation.
@MainActor
private final class LiveSpeech: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let check: CapabilityCheck
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audio = AVAudioEngine()
    private let synth = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var retryTimer: Timer?
    private var speakingWatchdog: Timer?
    private var configObserver: NSObjectProtocol?
    #if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    #endif
    private let sink = BufferSink()
    private var gate = SpeechGate()
    private var taskStarted = Date()
    private var restarts = RecognitionRestarts()
    private var latest = ""
    private var onHeard: ((String, Bool) -> Void)?
    private var speakingDone: ((Bool) -> Void)?
    private var playbackID = 0
    private var activePlaybackID: Int?
    private var utteranceIDs: [ObjectIdentifier: Int] = [:]
    var isSpeaking: Bool { gate.speaking }
    /// Set while a playback-only session is active (or being activated).
    private var outputActive = false
    private var releaseTimer: Timer?
    /// An utterance or audio player waiting for the playback session before it starts.
    private var pending: AVSpeechUtterance?
    private var pendingPlayer: AVAudioPlayer?
    /// Audio session changes, in order, off the main thread.
    private nonisolated static let sessionQueue = DispatchQueue(label: "ganclaw.audio-session", qos: .userInitiated)

    /// How long a pause ends an utterance.
    private let silence: TimeInterval = 0.85

    init(check: CapabilityCheck) {
        self.check = check
        super.init()
        synth.delegate = self
    }

    func requestAccess() async throws {
        try check.require(.speechRecognition) // also requires .microphone
        guard await Self.speechAuthorized() else { throw PlatformError.denied(.speechRecognition) }
        guard await AVAudioApplication.requestRecordPermission() else { throw PlatformError.denied(.microphone) }
    }

    private nonisolated static func speechAuthorized() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                c.resume(returning: status == .authorized)
            }
        }
    }

    func listen(_ onHeard: @escaping (String, Bool) -> Void) throws {
        try check.require(.speechRecognition)
        self.onHeard = onHeard
        restarts = RecognitionRestarts()
        teardownTask()
        do {
            try startAudio()
            let action = gate.beginListening(at: Date())
            switch action {
            case .none:
                break
            case .startNow:
                try startTask()
            case let .wait(delay, token):
                scheduleTimer(after: delay, token: token)
            }
        } catch {
            self.onHeard = nil
            gate.stopListening()
            teardownTask()
            stopAudio()
            throw error
        }
    }

    func stopListening() {
        onHeard = nil
        gate.stopListening()
        teardownTask()
        stopAudio()
    }

    // MARK: Audio: runs for the whole listening session

    /// Starts the mic once. Recognition tasks come and go (one per
    /// utterance) without touching it: stopping and restarting the engine
    /// toggles the system's mic indicator and drops audio between tasks.
    private func startAudio() throws {
        guard !audio.isRunning else { return }
        releaseTimer?.invalidate()
        releaseTimer = nil
        outputActive = false // drive mode's session replaces the playback one
        // In order after any queued playback-session change. Synchronous:
        // the engine below needs the session, and starting drive mode is a
        // deliberate tap where a brief wait is fine.
        #if os(iOS)
        try Self.sessionQueue.sync {
            let session = AVAudioSession.sharedInstance()
            // Use .default mode instead of .voiceChat to avoid forced telephony EQ
            // on speaker/wired/A2DP playback while preserving .allowBluetooth for
            // Bluetooth headset microphones and AVAudioEngine voice processing below.
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker, .duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        }
        #endif

        let input = audio.inputNode
        #if !os(macOS)
        // Voice processing helps suppress road and ambient noise on iOS. On
        // the Mac it changes the input format under the engine, and a tap that
        // no longer matches the hardware raises an Objective-C exception Swift
        // can't catch. Recognition still pauses during TTS on every platform
        // because AVSpeechSynthesizer does not render through this engine.
        try? input.setVoiceProcessingEnabled(true)
        #endif
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw PlatformError.unavailable("No microphone is available.")
        }
        input.removeTap(onBus: 0) // a failed earlier start may have left one
        // nil format: the tap takes the bus's own current format, which is
        // always valid for it. Buffers go to whichever task is current.
        let sink = self.sink
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buf, _ in
            sink.append(buf)
        }
        audio.prepare()
        do {
            try audio.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audio, queue: nil
        ) { @Sendable [weak self] _ in
            Task { @MainActor in self?.audioConfigurationChanged() }
        }
        updateInterruptionObserver()
    }

    private func stopAudio() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if audio.isRunning { audio.stop() }
        audio.inputNode.removeTap(onBus: 0)
        updateInterruptionObserver()
    }

    /// Watches iOS audio-session interruptions (phone calls, Siri, navigation
    /// prompts) while Drive Mode or TTS is active so an interrupted synthesizer
    /// can never leave recognition permanently suspended.
    private func updateInterruptionObserver() {
        #if os(iOS)
        let needed = onHeard != nil || gate.speaking || audio.isRunning
        if needed, interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: nil
            ) { @Sendable [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor in self?.handleAudioInterruption(rawType: rawType) }
            }
        } else if !needed, let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        #endif
    }

    #if os(iOS)
    private func handleAudioInterruption(rawType: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            teardownTask()
            stopAudio()
            if activePlaybackID != nil {
                stopSpeaking()
            } else if onHeard != nil {
                // Apple does not guarantee a matching .ended notification; keep
                // retrying so Drive Mode recovers once the session is free.
                apply(gate.planStart(requestedDelay: 2, at: Date()))
            }
        case .ended:
            guard onHeard != nil else { return }
            if !audio.isRunning {
                do { try startAudio() } catch {
                    apply(gate.planStart(requestedDelay: 1, at: Date()))
                    return
                }
            }
            if task == nil {
                apply(gate.planStart(requestedDelay: 0.5, at: Date()))
            }
        @unknown default:
            break
        }
    }
    #endif

    /// The input device changed (headphones, another app, speech output):
    /// the engine has stopped. Start it again with the new format.
    private func audioConfigurationChanged() {
        guard onHeard != nil else { return }
        stopAudio()
        do {
            try startAudio()
        } catch {
            teardownTask()
            apply(gate.planStart(requestedDelay: 1, at: Date()))
            return
        }
        // Hardware format may have changed; restart an active task so the
        // recognition request doesn't receive mixed formats. While speaking or
        // cooling down, task is nil and recognition stays suspended.
        if task != nil {
            teardownTask()
            apply(gate.planStart(requestedDelay: 0, at: Date()))
        }
    }

    // MARK: Recognition: one task per utterance

    private func startTask() throws {
        guard task == nil else { return }
        guard gate.listening, !gate.isSuspended(at: Date()) else { return }
        if !audio.isRunning { try startAudio() }
        guard let recognizer, recognizer.isAvailable else {
            throw PlatformError.unavailable("Speech recognition isn't available right now.")
        }
        let now = Date()
        guard let gen = gate.startTask(at: now) else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if restarts.onDeviceAllowed, recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        latest = ""
        taskStarted = now
        request = req
        sink.request = req
        task = recognizer.recognitionTask(with: req) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let ended = error != nil || (result?.isFinal ?? false)
            Task { @MainActor in self?.handle(gen, text: text, ended: ended, failed: error != nil) }
        }
    }

    /// Stops the current task and cancels its timers. Callbacks from a
    /// cancelled task may still arrive; bumping the gate generation drops them,
    /// otherwise each cancel would restart the task that replaced it, forever.
    private func teardownTask() {
        gate.invalidateTaskAndSchedule()
        silenceTimer?.invalidate()
        silenceTimer = nil
        retryTimer?.invalidate()
        retryTimer = nil
        sink.request = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        latest = ""
    }

    private func handle(_ gen: Int, text: String?, ended: Bool, failed: Bool) {
        let now = Date()
        guard gate.acceptsTaskCallback(generation: gen, at: now), onHeard != nil else { return }
        if let text, text != latest {
            latest = text
            restarts.heard()
            onHeard?(text, false)
            silenceTimer?.invalidate()
            silenceTimer = Timer.scheduledTimer(withTimeInterval: silence, repeats: false) { @Sendable [weak self] _ in
                Task { @MainActor in self?.finishUtterance(gen) }
            }
        }
        if ended {
            if !latest.isEmpty {
                finishUtterance(gen)
            } else {
                let delay = restarts.ended(after: now.timeIntervalSince(taskStarted), failed: failed)
                teardownTask()
                apply(gate.planStart(requestedDelay: delay, at: now))
            }
        }
    }

    private func finishUtterance(_ gen: Int) {
        let now = Date()
        guard gate.acceptsTaskCallback(generation: gen, at: now), onHeard != nil else { return }
        let text = latest.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = restarts.ended(after: .infinity, failed: false)
        teardownTask()
        if !text.isEmpty { onHeard?(text, true) }
        apply(gate.planStart(requestedDelay: 0, at: Date()))
    }

    private func apply(_ action: SpeechGate.ResumeAction) {
        retryTimer?.invalidate()
        retryTimer = nil
        switch action {
        case .none:
            break
        case .startNow:
            if (try? startTask()) == nil {
                apply(gate.planStart(requestedDelay: 1, at: Date()))
            }
        case let .wait(delay, token):
            scheduleTimer(after: delay, token: token)
        }
    }

    private func scheduleTimer(after delay: TimeInterval, token: Int) {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { @Sendable [weak self] _ in
            Task { @MainActor in self?.resumeTimerFired(token: token) }
        }
    }

    private func resumeTimerFired(token: Int) {
        guard token == gate.scheduleToken else { return }
        retryTimer = nil
        apply(gate.timerFired(token: token, at: Date()))
    }

    private func postSpeechCooldown() -> TimeInterval {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let externalPorts: [AVAudioSession.Port] = [
            .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio, .airPlay,
        ]
        let external = session.currentRoute.outputs.contains { externalPorts.contains($0.portType) }
        return SpeechGate.cooldown(outputLatency: session.outputLatency, externalRoute: external)
        #else
        return SpeechGate.cooldown(outputLatency: 0, externalRoute: false)
        #endif
    }

    var preferences: SpeechPreferences {
        guard let data = UserDefaults.standard.data(forKey: "speech.preferences"),
              let value = try? JSONDecoder().decode(SpeechPreferences.self, from: data) else { return SpeechPreferences() }
        return value
    }

    func savePreferences(_ value: SpeechPreferences) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: "speech.preferences")
        }
    }

    func speak(_ text: String, done: @escaping () -> Void) {
        stopSpeaking(notify: false)
        gate.beginSpeaking()
        teardownTask() // the mic stays on; recognition pauses until playback + cooldown finish
        let u = AVSpeechUtterance(string: text)
        let settings = preferences
        if !settings.voiceID.isEmpty { u.voice = AVSpeechSynthesisVoice(identifier: settings.voiceID) }
        u.rate = settings.rate(default: AVSpeechUtteranceDefaultSpeechRate,
                               min: AVSpeechUtteranceMinimumSpeechRate, max: AVSpeechUtteranceMaximumSpeechRate)
        playbackID += 1
        let id = playbackID
        activePlaybackID = id
        utteranceIDs[ObjectIdentifier(u)] = id
        speakingDone = { _ in done() }
        updateInterruptionObserver()
        armSpeakingWatchdog(id, after: 8)
        if audio.isRunning {
            synth.speak(u)
        } else {
            pending = u
            prepareOutput { [weak self] in self?.speakPending(id) }
        }
    }

    func playAudio(_ data: Data, done: @escaping (Bool) -> Void) {
        guard let audioPlayer = (try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue)) ?? (try? AVAudioPlayer(data: data)),
              audioPlayer.prepareToPlay() else {
            done(false)
            return
        }
        stopSpeaking(notify: false)
        gate.beginSpeaking()
        teardownTask() // the mic stays on; recognition pauses until playback + cooldown finish
        audioPlayer.delegate = self
        playbackID += 1
        let id = playbackID
        activePlaybackID = id
        speakingDone = done
        updateInterruptionObserver()
        armSpeakingWatchdog(id, after: 8)
        if audio.isRunning {
            player = audioPlayer
            if !audioPlayer.play() {
                finishedSpeaking(id, playedAudio: false, succeeded: false)
            }
        } else {
            pendingPlayer = audioPlayer
            prepareOutput { [weak self] in self?.playPendingAudio(id) }
        }
    }

    private func speakPending(_ id: Int) {
        guard activePlaybackID == id, let u = pending else { return } // stopped or replaced meanwhile
        pending = nil
        armSpeakingWatchdog(id, after: 8)
        synth.speak(u)
    }

    private func playPendingAudio(_ id: Int) {
        guard activePlaybackID == id, let audioPlayer = pendingPlayer else { return }
        pendingPlayer = nil
        player = audioPlayer
        armSpeakingWatchdog(id, after: 8)
        if !audioPlayer.play() {
            finishedSpeaking(id, playedAudio: false, succeeded: false)
        }
    }

    /// Safeguard against AVSpeechSynthesizer or AVAudioPlayer silently dropping
    /// its completion callback (e.g. after an OS audio interruption). Never cuts
    /// off active playback: while speaking/playing, it simply re-arms.
    private func armSpeakingWatchdog(_ id: Int, after delay: TimeInterval) {
        speakingWatchdog?.invalidate()
        speakingWatchdog = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { @Sendable [weak self] _ in
            Task { @MainActor in self?.checkSpeakingWatchdog(id) }
        }
    }

    private func checkSpeakingWatchdog(_ id: Int) {
        guard id == activePlaybackID else { return }
        if pending != nil || pendingPlayer != nil || (synth.isSpeaking && !synth.isPaused) || (player?.isPlaying == true) {
            armSpeakingWatchdog(id, after: 5)
            return
        }
        if synth.isPaused || synth.isSpeaking { _ = synth.stopSpeaking(at: .immediate) }
        if let activePlayer = player {
            activePlayer.delegate = nil
            activePlayer.stop()
            player = nil
        }
        finishedSpeaking(id, playedAudio: true, succeeded: true)
    }
    /// Outside drive mode nothing has configured the audio session, and the
    /// default one is silenced by the ring/silent switch, so a reply or a
    /// voice sample played with the phone on silent made no sound. Speech
    /// is the point here: play it like a podcast app does, ducking music.
    /// While listening, drive mode's play-and-record session already
    /// plays out loud; leave it alone.
    ///
    /// Session changes block for a while, so they run on their own serial
    /// queue (Xcode flags them on the main thread), and `ready` runs back on
    /// the main actor once the session is set.
    private func prepareOutput(_ ready: @escaping @MainActor @Sendable () -> Void) {
        releaseTimer?.invalidate()
        releaseTimer = nil
        if outputActive {
            ready()
            return
        }
        outputActive = true
        Self.sessionQueue.async {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try? session.setActive(true)
            #endif
            Task { @MainActor in ready() }
        }
    }

    /// Lets music ducked for a reply come back up, after a moment so tapping
    /// through voice samples doesn't toggle the session for each one.
    private func releaseOutput() {
        guard outputActive, !audio.isRunning else { return }
        releaseTimer?.invalidate()
        releaseTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { @Sendable [weak self] _ in
            Task { @MainActor in self?.deactivateOutput() }
        }
    }

    private func deactivateOutput() {
        releaseTimer = nil
        guard outputActive, !isSpeaking, !audio.isRunning else { return }
        outputActive = false
        Self.sessionQueue.async {
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    func stopSpeaking() {
        stopSpeaking(notify: true)
    }

    func relinquishAudioSession() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        outputActive = false
        Self.sessionQueue.sync {}
    }

    private func stopSpeaking(notify: Bool) {
        guard let id = activePlaybackID else { return }
        var hadPendingOnly = false
        var hadPlayer = false
        if pending != nil {
            pending = nil
            hadPendingOnly = true
        }
        if let queuedPlayer = pendingPlayer {
            queuedPlayer.delegate = nil
            pendingPlayer = nil
            hadPendingOnly = true
        }
        if let activePlayer = player {
            activePlayer.delegate = nil
            activePlayer.stop()
            player = nil
            hadPlayer = true
        }
        let synthStopped = !hadPendingOnly && !hadPlayer && synth.stopSpeaking(at: .immediate)
        if !notify {
            speakingWatchdog?.invalidate()
            speakingWatchdog = nil
            activePlaybackID = nil
            playbackID += 1
            utteranceIDs.removeAll()
            speakingDone = nil
            return
        }
        if hadPendingOnly {
            // Not handed to the synthesizer or player yet: end without cooldown
            // on a later turn of the main actor, matching a delegate cancel.
            Task { @MainActor in self.finishedSpeaking(id, playedAudio: false, succeeded: true) }
        } else if hadPlayer || !synthStopped {
            // AVAudioPlayer.stop() does not fire a delegate callback, and an
            // already-idle synthesizer won't either: still finish so recognition
            // can never stay suspended forever.
            Task { @MainActor in self.finishedSpeaking(id, playedAudio: true, succeeded: true) }
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        let key = ObjectIdentifier(u)
        Task { @MainActor in
            guard let id = self.utteranceIDs.removeValue(forKey: key) else { return }
            self.finishedSpeaking(id, playedAudio: true, succeeded: true)
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        let key = ObjectIdentifier(u)
        Task { @MainActor in
            guard let id = self.utteranceIDs.removeValue(forKey: key) else { return }
            self.finishedSpeaking(id, playedAudio: true, succeeded: true)
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(p)
        Task { @MainActor in
            guard let active = self.player, ObjectIdentifier(active) == playerID, let id = self.activePlaybackID else { return }
            self.finishedSpeaking(id, playedAudio: true, succeeded: flag)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ p: AVAudioPlayer, error: (any Error)?) {
        let playerID = ObjectIdentifier(p)
        Task { @MainActor in
            guard let active = self.player, ObjectIdentifier(active) == playerID, let id = self.activePlaybackID else { return }
            self.finishedSpeaking(id, playedAudio: true, succeeded: false)
        }
    }

    /// Ignores the end of an utterance or audio clip a newer one replaced.
    private func finishedSpeaking(_ id: Int, playedAudio: Bool, succeeded: Bool = true) {
        guard id == activePlaybackID else { return }
        activePlaybackID = nil
        speakingWatchdog?.invalidate()
        speakingWatchdog = nil
        player?.delegate = nil
        player = nil
        pending = nil
        pendingPlayer = nil
        utteranceIDs.removeAll()
        let cooldown = playedAudio ? postSpeechCooldown() : 0
        let action = gate.finishSpeaking(at: Date(), cooldown: cooldown)
        apply(action)
        releaseOutput()
        updateInterruptionObserver()
        let done = speakingDone
        speakingDone = nil
        done?(succeeded)
    }
}

/// Hands mic buffers (audio thread) to the current recognition request
/// (main actor), which changes once per utterance.
private final class BufferSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?

    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.withLock { _request } }
        set { lock.withLock { _request = newValue } }
    }

    func append(_ buffer: AVAudioPCMBuffer) { request?.append(buffer) }
}
