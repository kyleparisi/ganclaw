import AVFoundation
import Foundation
import GanclawDesktopCore

/// Blocks redirects on Gemini Live WebSocket upgrades so API keys can never be forwarded.
private final class LiveNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Live UI updates published by `GeminiLiveSession` to the floating command bar.
struct LiveSessionUpdate: Sendable {
    enum State: Equatable, Sendable {
        case idle
        case connecting
        case live
        case error(String)
    }

    var sessionID: UUID
    var state: State
    var userTranscript: String?
    var assistantTranscript: String?
    var statusNote: String?
    var micLevel: Float?
}

/// Single-use direct Mac → Gemini Live (`BidiGenerateContent`) full-duplex voice +
/// 1 fps screen-streaming session with ordered mic sending and local tool execution.
actor GeminiLiveSession {
    let sessionID = UUID()

    private let apiKey: String
    private let model: String
    private let controller: DesktopController
    private let pauseFlag: PauseFlag
    private let onUpdate: @Sendable (LiveSessionUpdate) -> Void

    private let session: URLSession
    private let redirectDelegate = LiveNoRedirectDelegate()
    private let audioIO = LiveAudioIO()

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var screenTask: Task<Void, Never>?
    private var micSendTask: Task<Void, Never>?
    private var micContinuation: AsyncStream<(Data, Float)>.Continuation?
    private var toolTask: Task<Void, Never>?
    private var active = false
    private var stopped = false
    private var ready = false
    private var lastFrameDigest: UInt64 = 0
    private var lastCaptureFrame: RectDTO?
    private var cancelledCallIDs: Set<String> = []
    private var userLine = ""
    private var assistantLine = ""

    init(
        apiKey: String,
        model: String = GeminiLiveProtocol.defaultModel,
        controller: DesktopController,
        pauseFlag: PauseFlag,
        onUpdate: @escaping @Sendable (LiveSessionUpdate) -> Void
    ) {
        self.apiKey = apiKey
        self.model = model
        self.controller = controller
        self.pauseFlag = pauseFlag
        self.onUpdate = onUpdate

        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        // Long request timeout so quiet idle periods do not drop the WebSocket.
        cfg.timeoutIntervalForRequest = 3600
        cfg.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: cfg, delegate: redirectDelegate, delegateQueue: nil)
    }

    func isReady() -> Bool {
        active && ready && !stopped
    }

    private func emit(
        state: LiveSessionUpdate.State,
        userTranscript: String? = nil,
        assistantTranscript: String? = nil,
        statusNote: String? = nil,
        micLevel: Float? = nil
    ) {
        onUpdate(LiveSessionUpdate(
            sessionID: sessionID,
            state: state,
            userTranscript: userTranscript,
            assistantTranscript: assistantTranscript,
            statusNote: statusNote,
            micLevel: micLevel
        ))
    }

    func start() async {
        guard !active, !stopped else { return }
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control is paused")
            return
        }
        guard !apiKey.isEmpty else {
            stop(errorMessage: "Missing runner.key (Google AI Studio API key)")
            return
        }

        emit(state: .connecting, statusNote: "Connecting to \(model)…")

        let micGranted = await requestMicrophonePermission()
        guard !stopped else { return }
        guard micGranted else {
            stop(errorMessage: "Microphone permission denied in System Settings")
            return
        }
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control is paused")
            return
        }

        active = true
        ready = false
        lastFrameDigest = 0
        userLine = ""
        assistantLine = ""
        cancelledCallIDs.removeAll()

        var req = URLRequest(url: GeminiLiveProtocol.websocketURL)
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let task = session.webSocketTask(with: req)
        self.wsTask = task
        task.resume()

        do {
            let setupData = try GeminiLiveProtocol.buildSetupMessage(model: model)
            try await sendJSON(setupData)
        } catch {
            stop(errorMessage: "Failed to initialize Gemini Live: \(error.localizedDescription)")
            return
        }
        guard !stopped else { return }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    func stop(errorMessage: String? = nil) {
        guard !stopped else { return }
        stopped = true
        let wasActive = active
        active = false
        ready = false

        micContinuation?.finish()
        micContinuation = nil
        micSendTask?.cancel()
        micSendTask = nil
        toolTask?.cancel()
        toolTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        screenTask?.cancel()
        screenTask = nil
        audioIO.stop()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        session.invalidateAndCancel()
        lastFrameDigest = 0
        cancelledCallIDs.removeAll()

        if let err = errorMessage {
            emit(state: .error(err))
        } else if wasActive {
            emit(state: .idle, statusNote: "Live stopped")
        } else {
            emit(state: .idle)
        }
    }

    /// Sends a typed command directly over the active Live WebSocket paired with a fresh
    /// inline screenshot so the exact visible screen is ordered with the prompt.
    /// Returns false if the session is not yet ready.
    @discardableResult
    func sendTypedCommand(_ text: String) async -> Bool {
        guard active, ready, !stopped else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control is paused")
            return false
        }

        var jpegB64: String?
        if let shot = try? await controller.screenshot(ScreenshotRequestDTO(
            scope: "window",
            maxWidth: 1024,
            quality: 0.62
        )) {
            jpegB64 = shot.dataBase64
            lastCaptureFrame = shot.captureFrame
        }
        guard active, ready, !stopped else { return false }
        do {
            let data = try GeminiLiveProtocol.buildTypedTurnMessage(text: trimmed, jpegBase64: jpegB64)
            userLine = trimmed
            assistantLine = ""
            emit(state: .live, userTranscript: trimmed, assistantTranscript: "")
            try await sendJSON(data)
            return true
        } catch {
            stop(errorMessage: "Send failed: \(error.localizedDescription)")
            return false
        }
    }

    private func receiveLoop() async {
        while active, !stopped, !Task.isCancelled, let task = wsTask {
            do {
                let message = try await task.receive()
                guard active, !stopped else { break }
                let rawData: Data
                switch message {
                case .string(let s):
                    rawData = Data(s.utf8)
                case .data(let d):
                    rawData = d
                @unknown default:
                    continue
                }
                await handleServerMessage(rawData)
            } catch {
                guard active, !stopped else { break }
                let reason = friendlyCloseReason(error: error, task: task)
                stop(errorMessage: reason)
                break
            }
        }
    }

    private func handleServerMessage(_ data: Data) async {
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control paused")
            return
        }
        let ev: GeminiLiveEvent
        do {
            ev = try GeminiLiveProtocol.parseServerEvent(from: data)
        } catch {
            return
        }

        if let errMsg = ev.errorMessage {
            stop(errorMessage: errMsg)
            return
        }

        if ev.ready && !ready {
            ready = true
            startMediaLoops()
            if active && !stopped {
                emit(state: .live, statusNote: "Live · \(model)")
            }
        }

        if ev.interrupted {
            audioIO.interruptPlayback()
            assistantLine = ""
        }

        if !ev.cancelledToolIDs.isEmpty {
            cancelledCallIDs.formUnion(ev.cancelledToolIDs)
            toolTask?.cancel()
        }

        if let u = ev.inputTranscript {
            userLine += u
            emit(state: .live, userTranscript: userLine)
        }

        if let a = ev.outputTranscript {
            assistantLine += a
            emit(state: .live, assistantTranscript: assistantLine)
        }

        for chunk in ev.audioChunks24k {
            audioIO.playPCM24k(chunk)
        }

        if !ev.toolCalls.isEmpty {
            let callsToRun = ev.toolCalls
            let frameSnapshot = lastCaptureFrame
            // Execute tool calls off the receive loop so barge-in (`interrupted`) and
            // `toolCallCancellation` frames keep being read in real time.
            let prevTask = toolTask
            toolTask = Task { [weak self] in
                await prevTask?.value
                guard let self else { return }
                for call in callsToRun {
                    if Task.isCancelled { break }
                    await self.executeToolCall(call, captureFrameAtCall: frameSnapshot)
                }
            }
        }

        if ev.turnComplete {
            userLine = ""
            assistantLine = ""
        }

        if ev.goAway {
            stop(errorMessage: "Gemini Live session ended by server (reconnect to continue)")
        }
    }

    private func startMediaLoops() {
        // 1. Bounded FIFO stream for mic chunks (max 1s buffered; strictly ordered sending).
        let (stream, micCont) = AsyncStream.makeStream(of: (Data, Float).self, bufferingPolicy: .bufferingNewest(25))
        self.micContinuation = micCont

        micSendTask?.cancel()
        micSendTask = Task { [weak self] in
            for await (pcm, rms) in stream {
                guard let self, !Task.isCancelled else { break }
                let keepGoing = await self.sendMicChunkOrdered(pcm, rms: rms)
                if !keepGoing { break }
            }
        }

        // 2. Start 16 kHz mic capture + 24 kHz playback with AEC & device-change handling.
        do {
            try audioIO.start(
                onMicChunk: { pcmChunk, rms in
                    micCont.yield((pcmChunk, rms))
                },
                onDeviceChanged: { [weak self] in
                    Task { [weak self] in
                        await self?.stop(errorMessage: "Audio device changed — click Live to reconnect")
                    }
                }
            )
        } catch {
            stop(errorMessage: error.localizedDescription)
            return
        }

        // 3. Start 1 fps changed-only warm SCStream screen loop.
        screenTask?.cancel()
        screenTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let stillLive = await self.sendScreenFrameIfChanged()
                if !stillLive { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func sendMicChunkOrdered(_ pcmData: Data, rms: Float) async -> Bool {
        guard active, ready, !stopped else { return false }
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control paused")
            return false
        }
        emit(state: .live, micLevel: min(1.0, rms * 6.0))
        guard let msg = try? GeminiLiveProtocol.buildAudioChunkMessage(pcm16kBase64: pcmData.base64EncodedString()) else {
            return true
        }
        try? await sendJSON(msg)
        return active && !stopped
    }

    private func sendScreenFrameIfChanged() async -> Bool {
        guard active, ready, !stopped else { return false }
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control paused")
            return false
        }
        do {
            let shot = try await controller.screenshot(ScreenshotRequestDTO(
                scope: "window",
                maxWidth: 1024,
                quality: 0.58
            ))
            guard active, ready, !stopped else { return false }
            guard let rawJPEG = Data(base64Encoded: shot.dataBase64) else { return true }
            let digest = GeminiLiveProtocol.frameDigest(rawJPEG, frame: shot.captureFrame)
            if digest == lastFrameDigest {
                return true
            }
            lastFrameDigest = digest
            lastCaptureFrame = shot.captureFrame
            let msg = try GeminiLiveProtocol.buildVideoFrameMessage(jpegBase64: shot.dataBase64)
            try await sendJSON(msg)
        } catch let err as DesktopError where err.statusCode == 403 {
            emit(state: .live, statusNote: "Screen paused (sensitive app or permission)")
        } catch {
            // Transient capture failure (e.g. no active window); retry next tick.
        }
        return active && !stopped
    }

    private func executeToolCall(_ call: LiveDesktopToolCall, captureFrameAtCall: RectDTO?) async {
        guard active, !stopped else { return }
        if cancelledCallIDs.remove(call.id) != nil { return }
        if pauseFlag.isPaused() {
            stop(errorMessage: "Desktop control paused")
            return
        }

        let t0 = Date()
        var details: [String] = []
        var ok = true
        var errText: String?

        if let decodeErr = call.decodeError {
            ok = false
            errText = decodeErr
        } else {
            let frameForCoords = captureFrameAtCall ?? lastCaptureFrame
            do {
                for step in call.steps {
                    if Task.isCancelled || cancelledCallIDs.contains(call.id) {
                        return
                    }
                    if pauseFlag.isPaused() {
                        throw DesktopError.forbidden("desktop control is paused")
                    }
                    let action = step.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    switch action {
                    case "open":
                        guard let appName = step.app, !appName.isEmpty else {
                            throw DesktopError.badRequest("open requires app")
                        }
                        let d = try await controller.openOrActivateApp(appName)
                        details.append(d)

                    case "click", "double_click", "right_click":
                        var targetPoint: PointDTO?
                        if let label = step.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                            do {
                                if let ocrHit = try await controller.findTextLabelPoint(query: label) {
                                    targetPoint = ocrHit.point
                                    details.append("ocr(\"\(ocrHit.matchedText)\")")
                                }
                            } catch let err as DesktopError where err.statusCode == 403 {
                                throw err
                            } catch {
                                // Non-fatal OCR error; fall back to normalized coordinates if provided.
                            }
                        }
                        if targetPoint == nil, let xn = step.x, let yn = step.y, let frame = frameForCoords {
                            targetPoint = GeminiLiveProtocol.normalizedToScreenPoint(xNorm: xn, yNorm: yn, captureFrame: frame)
                        }
                        guard let pt = targetPoint else {
                            throw DesktopError.notFound("could not locate target for \(action)")
                        }
                        let res = try await controller.act(ActRequestDTO(steps: [
                            ActionStepDTO(action: action, x: pt.x, y: pt.y),
                        ]))
                        details.append(contentsOf: res.results.map(\.detail))

                    case "drag":
                        guard let xn = step.x, let yn = step.y,
                              let txn = step.toX, let tyn = step.toY,
                              let frame = frameForCoords,
                              let from = GeminiLiveProtocol.normalizedToScreenPoint(xNorm: xn, yNorm: yn, captureFrame: frame),
                              let to = GeminiLiveProtocol.normalizedToScreenPoint(xNorm: txn, yNorm: tyn, captureFrame: frame) else {
                            throw DesktopError.badRequest("drag requires valid 0-1000 x, y, to_x, to_y")
                        }
                        let res = try await controller.act(ActRequestDTO(steps: [
                            ActionStepDTO(action: "drag", x: from.x, y: from.y, toX: to.x, toY: to.y),
                        ]))
                        details.append(contentsOf: res.results.map(\.detail))

                    case "type":
                        let res = try await controller.act(ActRequestDTO(steps: [
                            ActionStepDTO(action: "type", text: step.text),
                        ]))
                        details.append(contentsOf: res.results.map(\.detail))

                    case "key":
                        let res = try await controller.act(ActRequestDTO(steps: [
                            ActionStepDTO(action: "key", key: step.key, modifiers: step.modifiers),
                        ]))
                        details.append(contentsOf: res.results.map(\.detail))

                    case "scroll":
                        let res = try await controller.act(ActRequestDTO(steps: [
                            ActionStepDTO(action: "scroll", dx: step.dx ?? 0, dy: step.dy ?? -420),
                        ]))
                        details.append(contentsOf: res.results.map(\.detail))

                    case "wait":
                        let ms = min(max(step.ms ?? 200, 0), 3000)
                        let res = try await controller.act(ActRequestDTO(steps: [
                            ActionStepDTO(action: "wait", ms: ms),
                        ]))
                        details.append(contentsOf: res.results.map(\.detail))

                    default:
                        throw DesktopError.badRequest("unsupported live action '\(action)'")
                    }
                }
            } catch {
                ok = false
                errText = error.localizedDescription
            }
        }

        guard active, !stopped, !Task.isCancelled else { return }

        // Wait briefly for compositor repaint, then pair toolResponse with a fresh warm JPEG.
        try? await Task.sleep(nanoseconds: 45_000_000)
        var freshJPEG: String?
        if let shot = try? await controller.screenshot(ScreenshotRequestDTO(
            scope: "window",
            maxWidth: 1024,
            quality: 0.6
        )) {
            freshJPEG = shot.dataBase64
            lastCaptureFrame = shot.captureFrame
            if let raw = Data(base64Encoded: shot.dataBase64) {
                lastFrameDigest = GeminiLiveProtocol.frameDigest(raw, frame: shot.captureFrame)
            }
        }

        let ms = max(1, Int((Date().timeIntervalSince(t0) * 1000.0).rounded()))
        let summary = ok ? details.joined(separator: "; ") : (errText ?? "action failed")
        emit(state: .live, statusNote: "\(ok ? "Ran" : "Failed") in \(ms)ms: \(summary.prefix(60))")

        guard active, !stopped else { return }
        if let msg = try? GeminiLiveProtocol.buildToolResponseMessage(
            callID: call.id,
            name: call.name,
            ok: ok,
            detail: summary,
            jpegBase64: freshJPEG
        ) {
            try? await sendJSON(msg)
        }
    }

    private func sendJSON(_ data: Data) async throws {
        guard let task = wsTask, let text = String(data: data, encoding: .utf8) else { return }
        try await task.send(.string(text))
    }

    private func requestMicrophonePermission() async -> Bool {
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

    private func friendlyCloseReason(error: Error, task: URLSessionWebSocketTask) -> String {
        if let reasonData = task.closeReason, !reasonData.isEmpty {
            let reason = TaskRunnerCore.sanitizeErrorPreview(reasonData)
            if !reason.isEmpty {
                return "Gemini Live closed (\(task.closeCode.rawValue)): \(reason)"
            }
        }
        return "Gemini Live disconnected: \(error.localizedDescription)"
    }
}
