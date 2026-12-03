import Foundation

/// Drive mode without a microphone or speaker. Tests feed it what the user
/// "says" (`hear`) and read back what the app spoke (`spoken`).
@MainActor
final class FakeSpeech {
    private(set) var spoken: [String] = []
    private(set) var playedAudio: [Data] = []
    /// The voice id in effect for each entry of `spoken` ("" = default).
    private(set) var voicesUsed: [String] = []
    private(set) var preferences = SpeechPreferences()
    let voices = [
        SpeechVoice(id: "fake.voice.ava", name: "Ava", language: "en-US", quality: "Premium"),
        SpeechVoice(id: "fake.voice.fred", name: "Fred", language: "en-US", quality: ""),
    ]
    private(set) var listening = false
    private(set) var isSpeaking = false
    private var onHeard: ((String, Bool) -> Void)?
    private var speakingDone: (() -> Void)?
    private var speakGeneration = 0

    var client: SpeechClient {
        SpeechClient(
            requestAccess: {},
            listen: { [unowned self] in onHeard = $0; listening = true },
            stopListening: { [unowned self] in listening = false; onHeard = nil },
            speak: { [unowned self] text, done in
                spoken.append(text)
                voicesUsed.append(preferences.voiceID)
                isSpeaking = true
                speakingDone = done
                speakGeneration += 1
                let gen = speakGeneration
                // Finish "speaking" after a beat so tests can see the phase.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard let self, self.speakGeneration == gen else { return }
                    self.finishSpeaking()
                }
            },
            playAudio: { [unowned self] data, done in
                playedAudio.append(data)
                isSpeaking = true
                speakingDone = { done(true) }
                speakGeneration += 1
                let gen = speakGeneration
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard let self, self.speakGeneration == gen else { return }
                    self.finishSpeaking()
                }
            },
            stopSpeaking: { [unowned self] in finishSpeaking() },
            voices: { [unowned self] in voices },
            loadPreferences: { [unowned self] in preferences },
            savePreferences: { [unowned self] in preferences = $0 },
            isSpeaking: { [unowned self] in isSpeaking }
        )
    }

    /// Simulates the user speaking `text`. Ignored while speaking, matching
    /// LiveSpeech's turn-taking so Drive Mode never hears its own TTS.
    func hear(_ text: String, final: Bool = true) {
        guard listening, !isSpeaking, let onHeard else { return }
        onHeard(text, final)
    }

    func finishSpeaking() {
        guard isSpeaking else { return }
        speakGeneration += 1
        isSpeaking = false
        let done = speakingDone
        speakingDone = nil
        done?()
    }
}
