import AVFoundation
import Foundation

/// Full-duplex macOS audio I/O for Gemini Live:
/// - Enables hardware voice processing (AEC) when supported so speaker audio does not echo into the mic
/// - Captures microphone audio and converts it to 16 kHz mono Int16 PCM (~40 ms chunks)
/// - Plays back 24 kHz mono Int16 PCM voice replies with instant barge-in interruption
/// - Safely handles audio device changes (`AVAudioEngineConfigurationChange`) without crashing
final class LiveAudioIO: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var configObserver: NSObjectProtocol?
    private var running = false
    private var pcmAccumulator = Data()
    private let chunkBytes = 1280 // 40 ms at 16 kHz mono Int16 (640 samples * 2 bytes)

    func start(
        onMicChunk: @escaping @Sendable (Data, Float) -> Void,
        onDeviceChanged: @escaping @Sendable () -> Void
    ) throws {
        stop()

        let eng = AVAudioEngine()
        let input = eng.inputNode
        // Enable hardware acoustic echo cancellation (AEC) when the audio device supports it.
        try? input.setVoiceProcessingEnabled(true)

        let player = AVAudioPlayerNode()
        guard let playFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false) else {
            throw DesktopError.internalError("failed to create 24 kHz audio playback format")
        }
        eng.attach(player)
        eng.connect(player, to: eng.mainMixerNode, format: playFmt)

        let hwFmt = input.outputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0 else {
            throw DesktopError.forbidden("microphone input is unavailable (grant Microphone permission to GanclawDesktop)")
        }
        guard let targetFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hwFmt, to: targetFmt) else {
            throw DesktopError.internalError("failed to initialize 16 kHz PCM audio converter")
        }

        pcmAccumulator.removeAll(keepingCapacity: true)
        let ratio = 16_000.0 / hwFmt.sampleRate

        input.installTap(onBus: 0, bufferSize: 1024, format: hwFmt) { [weak self] buffer, _ in
            guard let self else { return }
            let outFrames = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outFrames) else { return }

            var consumed = false
            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard (status == .haveData || status == .inputRanDry), convErr == nil, outBuf.frameLength > 0,
                  let ch = outBuf.int16ChannelData else {
                return
            }

            let sampleCount = Int(outBuf.frameLength)
            let byteCount = sampleCount * MemoryLayout<Int16>.size
            let chunkData = Data(bytes: ch[0], count: byteCount)

            var sumSq: Double = 0
            for i in 0..<sampleCount {
                let s = Double(ch[0][i]) / 32768.0
                sumSq += s * s
            }
            let rms = Float(sqrt(sumSq / Double(max(sampleCount, 1))))

            var readyChunks: [Data] = []
            self.lock.withLock {
                guard self.running else { return }
                self.pcmAccumulator.append(chunkData)
                while self.pcmAccumulator.count >= self.chunkBytes {
                    readyChunks.append(self.pcmAccumulator.prefix(self.chunkBytes))
                    self.pcmAccumulator.removeFirst(self.chunkBytes)
                }
            }
            for c in readyChunks {
                onMicChunk(c, rms)
            }
        }

        let obs = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self] _ in
            self?.stop()
            onDeviceChanged()
        }

        eng.prepare()
        do {
            try eng.start()
        } catch {
            NotificationCenter.default.removeObserver(obs)
            input.removeTap(onBus: 0)
            throw error
        }
        player.play()

        lock.withLock {
            self.engine = eng
            self.playerNode = player
            self.playbackFormat = playFmt
            self.configObserver = obs
            self.running = true
        }
    }

    /// Schedules a 24 kHz mono Int16 PCM chunk from Gemini Live for immediate playback.
    func playPCM24k(_ pcmData: Data) {
        let (eng, player, fmt, isRunning): (AVAudioEngine?, AVAudioPlayerNode?, AVAudioFormat?, Bool) = lock.withLock {
            (engine, playerNode, playbackFormat, running)
        }
        guard isRunning, let eng, eng.isRunning, let player, let fmt else { return }
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = buf.floatChannelData?[0] else {
            return
        }
        buf.frameLength = AVAudioFrameCount(sampleCount)
        pcmData.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress else { return }
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                dst[i] = Float(src[i]) * scale
            }
        }
        if !player.isPlaying {
            player.play()
        }
        player.scheduleBuffer(buf, completionHandler: nil)
    }

    /// Immediately cuts off assistant speech when the user barges in.
    func interruptPlayback() {
        let (eng, player): (AVAudioEngine?, AVAudioPlayerNode?) = lock.withLock {
            running ? (engine, playerNode) : (nil, nil)
        }
        guard let eng, eng.isRunning, let player else { return }
        player.stop()
        player.play()
    }

    func stop() {
        let (eng, player, obs): (AVAudioEngine?, AVAudioPlayerNode?, NSObjectProtocol?) = lock.withLock {
            running = false
            pcmAccumulator.removeAll(keepingCapacity: false)
            let e = engine
            let p = playerNode
            let o = configObserver
            engine = nil
            playerNode = nil
            playbackFormat = nil
            configObserver = nil
            return (e, p, o)
        }
        if let o = obs {
            NotificationCenter.default.removeObserver(o)
        }
        player?.stop()
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
    }
}
