import Foundation

/// Coordinates speech recognition with TTS playback so the microphone never
/// transcribes the app's own spoken output. Pure, so all lifecycle races and
/// post-TTS cooldown timing are unit-tested deterministically.
///
/// Turn-taking applies on every platform (iOS and macOS): AVSpeechSynthesizer
/// does not render through AVAudioEngine's voice-processing unit, so hardware
/// echo cancellation cannot reliably suppress TTS over speakerphone,
/// Bluetooth, or CarPlay. Recognition stops before synthesis starts and stays
/// suspended until playback ends plus a route-aware acoustic tail cooldown.
struct SpeechGate {
    /// Minimum pause after TTS ends on built-in speakers or wired audio.
    static let localCooldown: TimeInterval = 0.6
    /// Minimum pause after TTS ends on wireless / car routes (Bluetooth,
    /// CarPlay, AirPlay) where output buffering and cabin echo extend past didFinish.
    static let externalRouteCooldown: TimeInterval = 1.0
    /// Upper bound on post-TTS cooldown so unusual latency reports never feel stuck.
    static let maxCooldown: TimeInterval = 2.0

    /// Computes how long recognition waits after TTS finishes before resuming.
    static func cooldown(outputLatency: TimeInterval, externalRoute: Bool) -> TimeInterval {
        let floor = externalRoute ? externalRouteCooldown : localCooldown
        let latency = outputLatency.isFinite && outputLatency > 0 ? outputLatency : 0
        return min(maxCooldown, floor + latency)
    }

    enum ResumeAction: Equatable {
        case none
        case startNow
        case wait(TimeInterval, token: Int)
    }

    /// True while Drive Mode wants recognition (between `listen` and `stopListening`).
    private(set) var listening = false
    /// True while an utterance is queued or actively speaking.
    private(set) var speaking = false
    /// Monotonic generation for the active recognition task; bumped on every stop
    /// so delayed Speech callbacks and silence timers from a cancelled task are dropped.
    private(set) var taskGeneration = 0
    /// Monotonic token for the scheduled restart/cooldown timer so stale timers
    /// cannot fire early and bypass a newer cooldown or speaking window.
    private(set) var scheduleToken = 0
    /// Earliest time recognition may start after the most recent TTS playback.
    private(set) var cooldownUntil: Date?

    /// True when audio buffers and recognition tasks must stay off.
    func isSuspended(at now: Date) -> Bool {
        speaking || remainingCooldown(at: now) > 0
    }

    /// Remaining post-TTS cooldown at `now` (0 if none or already elapsed).
    func remainingCooldown(at now: Date) -> TimeInterval {
        guard let until = cooldownUntil else { return 0 }
        return max(0, until.timeIntervalSince(now))
    }

    /// Drive Mode started listening (or resumed from pause).
    mutating func beginListening(at now: Date) -> ResumeAction {
        listening = true
        return planStart(requestedDelay: 0, at: now)
    }

    /// Drive Mode stopped listening (muted or exited).
    mutating func stopListening() {
        listening = false
        invalidateTaskAndSchedule()
    }

    /// TTS is about to speak an utterance. Stops any active recognition task
    /// and clears any pending restart/cooldown timer.
    mutating func beginSpeaking() {
        speaking = true
        cooldownUntil = nil
        invalidateTaskAndSchedule()
    }

    /// TTS finished (or was cancelled). If audio actually played (`cooldown > 0`),
    /// keeps recognition suspended until `now + cooldown` so speaker/Bluetooth tail
    /// clears before a new recognition task starts.
    mutating func finishSpeaking(at now: Date, cooldown: TimeInterval) -> ResumeAction {
        speaking = false
        let wait = cooldown.isFinite && cooldown > 0 ? cooldown : 0
        cooldownUntil = wait > 0 ? now.addingTimeInterval(wait) : nil
        return planStart(requestedDelay: 0, at: now)
    }

    /// Invalidates the current recognition task and any scheduled restart.
    mutating func invalidateTaskAndSchedule() {
        taskGeneration += 1
        scheduleToken += 1
    }

    /// Starts a new task generation if recognition is allowed right now.
    /// Returns the new task generation, or nil if listening is off or suspended.
    mutating func startTask(at now: Date) -> Int? {
        guard listening, !isSuspended(at: now) else { return nil }
        cooldownUntil = nil
        taskGeneration += 1
        scheduleToken += 1
        return taskGeneration
    }

    /// True only if a recognition callback or silence timer belongs to the
    /// current active task while listening and not suspended.
    func acceptsTaskCallback(generation: Int, at now: Date) -> Bool {
        listening && !isSuspended(at: now) && generation == taskGeneration
    }

    /// Plans when to start (or restart) recognition after `requestedDelay`.
    /// Never starts while speaking, and never starts earlier than `cooldownUntil`.
    mutating func planStart(requestedDelay: TimeInterval, at now: Date) -> ResumeAction {
        scheduleToken += 1
        guard listening, !speaking else { return .none }
        let requested = requestedDelay.isFinite && requestedDelay > 0 ? requestedDelay : 0
        let delay = max(requested, remainingCooldown(at: now))
        if delay <= 0 {
            cooldownUntil = nil
            return .startNow
        }
        return .wait(delay, token: scheduleToken)
    }

    /// Called when a scheduled restart/cooldown timer fires. Drops stale timers
    /// whose token no longer matches, and re-checks speaking/cooldown state.
    mutating func timerFired(token: Int, at now: Date) -> ResumeAction {
        guard token == scheduleToken, listening, !speaking else { return .none }
        let remaining = remainingCooldown(at: now)
        if remaining > 0 {
            scheduleToken += 1
            return .wait(remaining, token: scheduleToken)
        }
        cooldownUntil = nil
        return .startNow
    }
}
