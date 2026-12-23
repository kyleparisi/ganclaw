import Darwin
import Foundation
import GanclawDesktopCore

/// Common task execution interface implemented by both the HTTP fast runner (`TaskRunner`)
/// and the zero-API-key ChatGPT subscription runner (`CodexRunner`).
protocol DesktopTaskExecuting: Sendable {
    func run(_ req: TaskRequestDTO) async throws -> TaskResponseDTO
    func runWithProgress(_ req: TaskRequestDTO, onProgress: (@Sendable (String) -> Void)?) async throws -> TaskResponseDTO
    func abortForPause() async
    nonisolated func terminateSync()
}

extension TaskRunner: DesktopTaskExecuting {
    func runWithProgress(_ req: TaskRequestDTO, onProgress: (@Sendable (String) -> Void)?) async throws -> TaskResponseDTO {
        try await run(req)
    }

    func abortForPause() async {}

    nonisolated func terminateSync() {}
}

/// Thread-safe handle to the active child PID & stderr tail so `applicationWillTerminate`
/// can terminate Codex synchronously without waiting on an actor hop.
private final class ChildProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var stderrTail = Data()
    private let maxStderrBytes = 4096

    func setPID(_ p: pid_t) {
        lock.withLock {
            pid = p
            stderrTail.removeAll(keepingCapacity: true)
        }
    }

    func clearPID(_ expected: pid_t) {
        lock.withLock {
            if pid == expected { pid = 0 }
        }
    }

    func appendStderr(_ chunk: Data) {
        lock.withLock {
            stderrTail.append(chunk)
            if stderrTail.count > maxStderrBytes {
                stderrTail = Data(stderrTail.suffix(maxStderrBytes))
            }
        }
    }

    func recentStderr() -> String {
        let data: Data = lock.withLock { stderrTail }
        return TaskRunnerCore.sanitizeErrorPreview(data, maxBytes: 400)
    }

    func terminateSync() {
        let p: pid_t = lock.withLock {
            let cur = pid
            pid = 0
            return cur
        }
        guard p > 0 else { return }
        _ = Darwin.kill(p, SIGTERM)
        // Brief grace wait before SIGKILL so quit does not orphan codex.
        for _ in 0..<10 {
            if Darwin.kill(p, 0) != 0 { return }
            usleep(20_000)
        }
        _ = Darwin.kill(p, SIGKILL)
    }
}

/// Per-process non-blocking stdin writer owning its own `dup()`ed write FD on a dedicated
/// serial queue so large screenshot writes never block the `CodexRunner` actor and FDs are
/// never double-closed.
private final class PipeWriter: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var fd: Int32
    private var closed = false

    init(dupFD: Int32, label: String) {
        self.fd = dupFD
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
        _ = fcntl(dupFD, F_SETNOSIGPIPE, 1)
    }

    func enqueue(_ data: Data, onWriteError: (@Sendable (String) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetFD: Int32 = self.lock.withLock { self.closed ? -1 : self.fd }
            guard targetFD >= 0 else { return }
            var written = 0
            let total = data.count
            var failedMsg: String?
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                while written < total {
                    let isClosed: Bool = self.lock.withLock { self.closed }
                    if isClosed { return }
                    let n = Darwin.write(targetFD, base.advanced(by: written), total - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        failedMsg = "Codex stdin write failed (errno=\(errno))"
                        break
                    }
                }
            }
            if let msg = failedMsg {
                onWriteError?(msg)
            }
        }
    }

    /// Marks the writer closed and schedules FD closure on the writer queue after any
    /// in-flight write unwinds (killing the child immediately unblocks any full-pipe write).
    func closeAsync() {
        let alreadyClosed: Bool = lock.withLock {
            if closed { return true }
            closed = true
            return false
        }
        guard !alreadyClosed else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let toClose: Int32 = self.lock.withLock {
                let cur = self.fd
                self.fd = -1
                return cur
            }
            if toClose >= 0 {
                _ = Darwin.close(toClose)
            }
        }
    }

    deinit {
        let toClose: Int32 = lock.withLock {
            let cur = fd
            fd = -1
            return cur
        }
        if toClose >= 0 {
            _ = Darwin.close(toClose)
        }
    }
}

/// Manages a warm local `codex app-server --stdio` subprocess authenticated with the
/// user's ChatGPT subscription (zero API key), exposing a single `desktop` dynamic tool
/// executed through `DesktopController` + Vision OCR under all guardrails.
actor CodexRunner: DesktopTaskExecuting {
    private let codexPath: String
    private let preferredModel: String?
    private let controller: DesktopController
    private let pauseFlag: PauseFlag

    private let childBox = ChildProcessBox()
    private var process: Process?
    private var processGeneration: UInt64 = 0
    private var stdinWriter: PipeWriter?
    private var stdoutTask: Task<Void, Never>?
    private var rpcSeq: Int = 0
    private var pendingRPCs: [Int: (cont: CheckedContinuation<[String: Any], Error>, timeoutTask: Task<Void, Never>)] = [:]
    private var selectedModel: CodexModelInfo?
    private var idleTask: Task<Void, Never>?
    private let idleTimeoutSeconds: UInt64 = 300 // 5 minutes
    private static let maxLineBytes = 16 * 1024 * 1024
    private static let maxTypeCharsPerBatch = 4000
    private static let maxWaitMSPerBatch = 10_000

    private var inFlight = false
    private var activeTurn: ActiveTurnState?

    private final class ActiveTurnState {
        let threadID: String
        var turnID: String?
        let targetApp: String?
        let lockedBundleID: String?
        let lockToTargetApp: Bool
        let deadline: Date
        let startTime: Date
        let initialCaptureMS: Int
        let maxRounds: Int
        let onProgress: (@Sendable (String) -> Void)?
        var lastCaptureFrame: RectDTO?
        var lastFrameDigest: UInt64 = 0
        var round: Int = 0
        var replyText: String = ""
        var logs: [TaskStepLogDTO] = []
        var toolBusy: Bool = false
        var toolTask: Task<Void, Never>?
        var continuation: CheckedContinuation<TaskResponseDTO, Error>?
        var finalResult: Result<TaskResponseDTO, Error>?

        init(
            threadID: String,
            targetApp: String?,
            lockedBundleID: String?,
            lockToTargetApp: Bool,
            deadline: Date,
            startTime: Date,
            initialCaptureMS: Int,
            maxRounds: Int,
            onProgress: (@Sendable (String) -> Void)?
        ) {
            self.threadID = threadID
            self.targetApp = targetApp
            self.lockedBundleID = lockedBundleID
            self.lockToTargetApp = lockToTargetApp
            self.deadline = deadline
            self.startTime = startTime
            self.initialCaptureMS = initialCaptureMS
            self.maxRounds = maxRounds
            self.onProgress = onProgress
        }
    }

    init(
        codexPath: String,
        preferredModel: String? = nil,
        controller: DesktopController,
        pauseFlag: PauseFlag
    ) {
        self.codexPath = codexPath
        self.preferredModel = preferredModel
        self.controller = controller
        self.pauseFlag = pauseFlag
    }

    nonisolated func terminateSync() {
        childBox.terminateSync()
    }

    func abortForPause() async {
        if let turn = activeTurn {
            abortTurn(turn, reason: "stopped: desktop control paused", errorToThrow: nil)
        }
    }

    func run(_ req: TaskRequestDTO) async throws -> TaskResponseDTO {
        try await runWithProgress(req, onProgress: nil)
    }

    func runWithProgress(
        _ req: TaskRequestDTO,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> TaskResponseDTO {
        let goal = req.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else {
            throw DesktopError.badRequest("goal must not be empty")
        }
        if pauseFlag.isPaused() {
            throw DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
        }
        guard !inFlight else {
            throw DesktopError.conflict("another desktop_task is already running; wait for it to finish before retrying")
        }
        inFlight = true
        defer { inFlight = false }

        let totalStart = Date()
        let timeoutMS = TaskRunnerCore.clampTimeoutMS(req.timeoutMS)
        let deadline = totalStart.addingTimeInterval(Double(timeoutMS) / 1000.0)
        let maxRounds = min(TaskRunnerCore.clampMaxSteps(req.maxSteps), CodexProtocol.maxRoundsPerTurn)
        let targetApp = req.app?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyApp = (targetApp?.isEmpty == false) ? targetApp : nil

        var lockedBundleID: String?
        if let appName = nonEmptyApp {
            _ = try await controller.act(ActRequestDTO(steps: [ActionStepDTO(action: "activate", app: appName)]))
            let st = await controller.state()
            lockedBundleID = st.frontmostApp?.bundleID
        }

        // Tier 0 fast path (~15-60 ms, 0 model calls).
        if let fast = try await controller.tryFastLocalCommand(
            goal,
            targetApp: nonEmptyApp,
            lockToTargetApp: nonEmptyApp != nil
        ) {
            let totalMS = elapsedMS(since: totalStart)
            return TaskResponseDTO(
                done: true,
                summary: fast.summary,
                iterations: 1,
                totalMS: totalMS,
                model: fast.tier,
                steps: [
                    TaskStepLogDTO(
                        iteration: 1,
                        captureMS: 0,
                        llmMS: 0,
                        actMS: totalMS,
                        usedVision: fast.tier == "vision-ocr",
                        actions: [fast.detail],
                        note: fast.summary
                    ),
                ]
            )
        }

        cancelIdleTimer()
        defer { scheduleIdleTimer() }

        onProgress?("Connecting to ChatGPT…")
        let model = try await ensureServerReady(deadline: deadline)

        try checkDeadlineAndPause(deadline: deadline)

        // Capture initial warm window screenshot (enforcing all sensitive-app guardrails).
        onProgress?("Looking…")
        let capStart = Date()
        let initialShot: ScreenshotResponseDTO?
        do {
            initialShot = try await controller.screenshot(ScreenshotRequestDTO(
                scope: "window",
                app: nonEmptyApp,
                maxWidth: 1024,
                quality: 0.62
            ))
        } catch let err as DesktopError where err.statusCode == 403 {
            throw err
        } catch {
            initialShot = nil
        }
        let initialCapMS = elapsedMS(since: capStart)

        try checkDeadlineAndPause(deadline: deadline)

        let threadRes = try await sendRPC(
            CodexProtocol.buildThreadStartRequest(
                id: nextID(),
                model: model.id,
                cwd: NSTemporaryDirectory()
            ),
            deadline: deadline
        )
        guard let threadObj = threadRes["thread"] as? [String: Any],
              let threadID = threadObj["id"] as? String, !threadID.isEmpty else {
            throw DesktopError.internalError("Codex thread/start returned no thread ID")
        }

        let turnState = ActiveTurnState(
            threadID: threadID,
            targetApp: nonEmptyApp,
            lockedBundleID: lockedBundleID,
            lockToTargetApp: nonEmptyApp != nil,
            deadline: deadline,
            startTime: totalStart,
            initialCaptureMS: initialCapMS,
            maxRounds: maxRounds,
            onProgress: onProgress
        )
        if let shot = initialShot {
            turnState.lastCaptureFrame = shot.captureFrame
            if let raw = Data(base64Encoded: shot.dataBase64) {
                turnState.lastFrameDigest = GeminiLiveProtocol.frameDigest(raw, frame: shot.captureFrame)
            }
        }
        self.activeTurn = turnState

        let imageURL = initialShot.map { "data:image/jpeg;base64,\($0.dataBase64)" }
        let promptText: String
        if let app = nonEmptyApp {
            promptText = "Target app: \(app)\nGoal: \(goal)"
        } else {
            promptText = goal
        }

        onProgress?("Thinking…")
        let turnStartRes: [String: Any]
        do {
            turnStartRes = try await sendRPC(
                CodexProtocol.buildTurnStartRequest(
                    id: nextID(),
                    threadID: threadID,
                    text: promptText,
                    imageDataURL: imageURL,
                    effort: "low",
                    usePriorityTier: model.supportsPriority
                ),
                deadline: deadline
            )
        } catch {
            if self.activeTurn === turnState { self.activeTurn = nil }
            throw error
        }

        guard let turnObj = turnStartRes["turn"] as? [String: Any],
              let turnID = turnObj["id"] as? String, !turnID.isEmpty else {
            if self.activeTurn === turnState { self.activeTurn = nil }
            throw DesktopError.internalError("Codex turn/start returned no turn ID")
        }
        turnState.turnID = turnID

        let remainingNS = UInt64(max(0.2, deadline.timeIntervalSinceNow) * 1_000_000_000)
        let deadlineWatcher = Task { [weak self] in
            try? await Task.sleep(nanoseconds: remainingNS)
            guard !Task.isCancelled else { return }
            await self?.abortTurn(turnState, reason: "timed out after \(timeoutMS)ms", errorToThrow: nil)
        }
        defer { deadlineWatcher.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TaskResponseDTO, Error>) in
                if let resolved = turnState.finalResult {
                    cont.resume(with: resolved)
                    return
                }
                if self.activeTurn !== turnState {
                    cont.resume(returning: TaskResponseDTO(
                        done: false,
                        summary: "turn ended before waiting",
                        iterations: turnState.logs.count,
                        totalMS: self.elapsedMS(since: totalStart),
                        model: model.id,
                        steps: turnState.logs
                    ))
                    return
                }
                turnState.continuation = cont
            }
        } onCancel: {
            Task { [weak self] in
                await self?.abortTurn(turnState, reason: "cancelled by client disconnect", errorToThrow: nil)
            }
        }
    }

    private func checkDeadlineAndPause(deadline: Date) throws {
        if Task.isCancelled {
            throw DesktopError.internalError("task cancelled")
        }
        if Date() >= deadline {
            throw DesktopError.internalError("task timed out")
        }
        if pauseFlag.isPaused() {
            throw DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
        }
    }

    // MARK: - Warm Process Lifecycle

    private func ensureServerReady(deadline: Date) async throws -> CodexModelInfo {
        if let proc = process, proc.isRunning, let model = selectedModel {
            return model
        }
        stopProcess(reason: "restarting")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codexPath)
        proc.arguments = [
            "app-server",
            "--stdio",
            "-c", "model_provider=\"openai\"",
            "-c", "web_search=\"disabled\"",
            "-c", "mcp_servers={}",
            "-c", "features.shell_tool=false",
            "-c", "features.apps=false",
        ]
        proc.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        proc.environment = CodexProtocol.sanitizedChildEnvironment(from: ProcessInfo.processInfo.environment)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            throw DesktopError.internalError("failed to launch codex at '\(codexPath)': \(error.localizedDescription)")
        }

        processGeneration &+= 1
        let gen = processGeneration

        // Duplicate all three parent FDs so our dedicated reader/writer queues own their
        // FDs exclusively, then close Foundation's FileHandles immediately (preventing double-close).
        let dupInFD = Darwin.dup(inPipe.fileHandleForWriting.fileDescriptor)
        let dupOutFD = Darwin.dup(outPipe.fileHandleForReading.fileDescriptor)
        let dupErrFD = Darwin.dup(errPipe.fileHandleForReading.fileDescriptor)
        try? inPipe.fileHandleForReading.close()
        try? inPipe.fileHandleForWriting.close()
        try? outPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForWriting.close()

        guard dupInFD >= 0, dupOutFD >= 0, dupErrFD >= 0 else {
            if dupInFD >= 0 { _ = Darwin.close(dupInFD) }
            if dupOutFD >= 0 { _ = Darwin.close(dupOutFD) }
            if dupErrFD >= 0 { _ = Darwin.close(dupErrFD) }
            proc.terminate()
            throw DesktopError.internalError("failed to duplicate Codex stdio descriptors")
        }

        self.process = proc
        self.stdinWriter = PipeWriter(dupFD: dupInFD, label: "dev.ganclaw.desktop.codex.stdin.\(gen)")
        self.childBox.setPID(proc.processIdentifier)

        // Per-process stderr drain queue capturing last 4 KB for diagnostics.
        let errBox = self.childBox
        let errQueue = DispatchQueue(label: "dev.ganclaw.desktop.codex.stderr.\(gen)", qos: .utility)
        errQueue.async {
            defer { _ = Darwin.close(dupErrFD) }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(dupErrFD, &buf, buf.count)
                if n > 0 {
                    errBox.appendStderr(Data(buf[0..<n]))
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }

        // Per-process stdout reader feeding a strict FIFO AsyncStream (O(n) newline scan).
        let (lineStream, lineCont) = AsyncStream.makeStream(of: Data.self)
        stdoutTask?.cancel()
        stdoutTask = Task { [weak self] in
            for await line in lineStream {
                guard let self, !Task.isCancelled else { break }
                await self.handleStdoutLine(line, generation: gen)
            }
            await self?.handleProcessEOF(proc, generation: gen)
        }

        let maxLine = Self.maxLineBytes
        let outQueue = DispatchQueue(label: "dev.ganclaw.desktop.codex.stdout.\(gen)", qos: .userInitiated)
        outQueue.async {
            defer { _ = Darwin.close(dupOutFD) }
            var buf = [UInt8](repeating: 0, count: 16384)
            var acc = Data()
            var lineStart = 0
            var scanPos = 0
            while true {
                let n = Darwin.read(dupOutFD, &buf, buf.count)
                if n > 0 {
                    acc.append(contentsOf: buf[0..<n])
                    while scanPos < acc.count, let nl = acc[scanPos...].firstIndex(of: 0x0A) {
                        let lineLen = nl - lineStart
                        if lineLen > 0 && lineLen <= maxLine {
                            lineCont.yield(Data(acc[lineStart..<nl]))
                        }
                        lineStart = nl + 1
                        scanPos = lineStart
                    }
                    scanPos = acc.count
                    if lineStart >= acc.count {
                        acc.removeAll(keepingCapacity: true)
                        lineStart = 0
                        scanPos = 0
                    } else if lineStart > 65536 {
                        acc = Data(acc[lineStart...])
                        lineStart = 0
                        scanPos = acc.count
                    } else if acc.count - lineStart > maxLine {
                        acc.removeAll(keepingCapacity: false)
                        lineStart = 0
                        scanPos = 0
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            lineCont.finish()
        }

        do {
            try checkDeadlineAndPause(deadline: deadline)
            _ = try await sendRPC(CodexProtocol.buildInitializeRequest(id: nextID()), deadline: deadline)
            try writeJSON(["method": "initialized", "params": [String: Any]()])

            try checkDeadlineAndPause(deadline: deadline)
            let acctRes = try await sendRPC(
                ["id": nextID(), "method": "account/read", "params": ["refreshToken": false]],
                deadline: deadline
            )
            let acctType = (acctRes["account"] as? [String: Any])?["type"] as? String
            guard acctType == "chatgpt" || acctType == "apiKey" else {
                stopProcess(reason: "not signed in")
                throw DesktopError.forbidden("Codex is not signed in with ChatGPT; sign in via ChatGPT.app or `codex login`")
            }

            try checkDeadlineAndPause(deadline: deadline)
            let modelsRes = try await sendRPC(
                ["id": nextID(), "method": "model/list", "params": [String: Any]()],
                deadline: deadline
            )
            let models = CodexProtocol.parseModelList(from: modelsRes)
            guard let chosen = CodexProtocol.selectModel(from: models, preferred: preferredModel) else {
                stopProcess(reason: "no vision model")
                throw DesktopError.internalError("no vision-capable model available in Codex account")
            }
            self.selectedModel = chosen
            return chosen
        } catch let err as DesktopError {
            let tail = childBox.recentStderr()
            stopProcess(reason: err.localizedDescription)
            if err.statusCode == 500, !tail.isEmpty {
                throw DesktopError.internalError("\(err.localizedDescription) (stderr: \(tail))")
            }
            throw err
        } catch {
            let tail = childBox.recentStderr()
            stopProcess(reason: error.localizedDescription)
            let suffix = tail.isEmpty ? "" : " (stderr: \(tail))"
            throw DesktopError.internalError("Codex startup failed: \(error.localizedDescription)\(suffix)")
        }
    }

    private func handleProcessEOF(_ exitedProc: Process, generation: UInt64) {
        guard processGeneration == generation, process === exitedProc else { return }
        let tail = childBox.recentStderr()
        let msg = tail.isEmpty ? "Codex app-server exited unexpectedly" : "Codex app-server exited: \(tail)"
        stopProcess(reason: msg)
    }

    private func stopProcess(reason: String) {
        stdoutTask?.cancel()
        stdoutTask = nil
        let proc = process
        process = nil
        selectedModel = nil

        let writer = stdinWriter
        stdinWriter = nil

        if let proc {
            let pid = proc.processIdentifier
            childBox.clearPID(pid)
            if proc.isRunning {
                proc.terminate()
                // Follow up with SIGKILL if child ignores SIGTERM after 500 ms.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(500)) {
                    if proc.isRunning {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        writer?.closeAsync()

        let pending = pendingRPCs
        pendingRPCs.removeAll()
        let err = DesktopError.internalError("Codex disconnected: \(reason)")
        for (_, entry) in pending {
            entry.timeoutTask.cancel()
            entry.cont.resume(throwing: err)
        }

        if let turn = activeTurn {
            finishTurn(turn, result: turn.logs.isEmpty
                ? .failure(err)
                : .success(TaskResponseDTO(
                    done: false,
                    summary: "stopped: \(reason)",
                    iterations: turn.logs.count,
                    totalMS: elapsedMS(since: turn.startTime),
                    model: "codex",
                    steps: turn.logs
                )))
        }
    }

    // MARK: - JSON-RPC Framing & Event Dispatch

    private func nextID() -> Int {
        rpcSeq += 1
        return rpcSeq
    }

    private func writeJSON(_ obj: [String: Any]) throws {
        guard let writer = stdinWriter else {
            throw DesktopError.internalError("Codex stdin is closed")
        }
        var data = try JSONSerialization.data(withJSONObject: obj, options: [])
        data.append(0x0A)
        let gen = processGeneration
        writer.enqueue(data) { [weak self] errMsg in
            Task { [weak self] in
                await self?.handleWriteError(errMsg, generation: gen)
            }
        }
    }

    private func handleWriteError(_ message: String, generation: UInt64) {
        guard processGeneration == generation else { return }
        stopProcess(reason: message)
    }

    private func sendRPC(_ payload: [String: Any], deadline: Date) async throws -> [String: Any] {
        guard let id = payload["id"] as? Int else {
            throw DesktopError.internalError("RPC payload missing integer id")
        }
        let timeoutSec = min(25.0, max(0.5, deadline.timeIntervalSinceNow))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
                let tTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await self?.failRPC(id: id, message: "Codex RPC request timed out")
                }
                pendingRPCs[id] = (cont: cont, timeoutTask: tTask)
                do {
                    try writeJSON(payload)
                } catch {
                    if let removed = pendingRPCs.removeValue(forKey: id) {
                        removed.timeoutTask.cancel()
                        removed.cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failRPC(id: id, message: "Codex RPC cancelled")
            }
        }
    }

    private func failRPC(id: Int, message: String) {
        guard let entry = pendingRPCs.removeValue(forKey: id) else { return }
        entry.timeoutTask.cancel()
        entry.cont.resume(throwing: DesktopError.internalError(message))
    }

    private func handleStdoutLine(_ data: Data, generation: UInt64) async {
        guard processGeneration == generation else { return }
        guard let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        // Server notification or server-initiated RPC request (has "method").
        if let method = msg["method"] as? String {
            let rpcID = msg["id"]
            if let rpcID, method != "item/tool/call" {
                try? writeJSON(CodexProtocol.buildUnsupportedMethodError(id: rpcID))
                return
            }
            let params = (msg["params"] as? [String: Any]) ?? [:]
            await handleServerEvent(method: method, rpcID: rpcID, params: params)
            return
        }

        // Response to one of our outgoing RPC calls.
        guard let id = msg["id"] as? Int, let entry = pendingRPCs.removeValue(forKey: id) else {
            return
        }
        entry.timeoutTask.cancel()
        if let errObj = msg["error"] as? [String: Any] {
            let errMsg = (errObj["message"] as? String) ?? "Codex RPC error"
            entry.cont.resume(throwing: DesktopError.internalError(errMsg))
        } else {
            let result = (msg["result"] as? [String: Any]) ?? [:]
            entry.cont.resume(returning: result)
        }
    }

    private func handleServerEvent(method: String, rpcID: Any?, params: [String: Any]) async {
        guard let turn = activeTurn else {
            if let rpcID {
                try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: "No active turn", imageDataURL: nil))
            }
            return
        }
        if let tid = params["threadId"] as? String, tid != turn.threadID {
            if let rpcID {
                try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: "Wrong thread", imageDataURL: nil))
            }
            return
        }
        if let turnID = turn.turnID {
            let msgTurnID = (params["turnId"] as? String) ?? ((params["turn"] as? [String: Any])?["id"] as? String)
            if let msgTurnID, msgTurnID != turnID {
                if let rpcID {
                    try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: "Wrong turn", imageDataURL: nil))
                }
                return
            }
        }

        switch method {
        case "item/started":
            // Fail closed if Codex attempts any built-in/MCP tool outside `desktop` dynamicToolCall.
            if let item = params["item"] as? [String: Any],
               let itemType = item["type"] as? String,
               !CodexProtocol.isAllowedStartedItemType(itemType) {
                let err = DesktopError.forbidden("Codex attempted disallowed built-in item type '\(itemType)'; aborted for safety")
                abortTurn(turn, reason: err.localizedDescription, errorToThrow: turn.logs.isEmpty ? err : nil)
            }

        case "item/tool/call":
            guard let rpcID else { return }
            if turn.toolBusy {
                try? writeJSON(CodexProtocol.buildToolResultResponse(
                    id: rpcID,
                    success: false,
                    text: "Another desktop tool call is still running; wait for its result before calling again.",
                    imageDataURL: nil
                ))
                return
            }
            turn.toolBusy = true
            turn.toolTask = Task { [weak self] in
                await self?.executeToolCall(turn: turn, rpcID: rpcID, params: params)
            }

        case "item/agentMessage/delta":
            if let delta = params["delta"] as? String, !delta.isEmpty {
                turn.replyText += delta
                turn.onProgress?(turn.replyText)
            }

        case "item/completed":
            if let item = params["item"] as? [String: Any],
               (item["type"] as? String) == "agentMessage",
               let text = item["text"] as? String, !text.isEmpty {
                turn.replyText = text
            }

        case "turn/completed":
            let status = ((params["turn"] as? [String: Any])?["status"] as? String) ?? "completed"
            let modelName = selectedModel?.id ?? "codex"
            if status == "completed" {
                let summary = turn.replyText.trimmingCharacters(in: .whitespacesAndNewlines)
                finishTurn(turn, result: .success(TaskResponseDTO(
                    done: true,
                    summary: summary.isEmpty ? "Completed" : summary,
                    iterations: max(1, turn.logs.count),
                    totalMS: elapsedMS(since: turn.startTime),
                    model: modelName,
                    steps: turn.logs
                )))
            } else {
                let errMsg = (((params["turn"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String)
                    ?? "ChatGPT turn ended with status '\(status)'"
                if turn.logs.isEmpty {
                    finishTurn(turn, result: .failure(DesktopError.internalError(errMsg)))
                } else {
                    finishTurn(turn, result: .success(TaskResponseDTO(
                        done: false,
                        summary: errMsg,
                        iterations: turn.logs.count,
                        totalMS: elapsedMS(since: turn.startTime),
                        model: modelName,
                        steps: turn.logs
                    )))
                }
            }

        default:
            break
        }
    }

    private func executeToolCall(turn: ActiveTurnState, rpcID: Any, params: [String: Any]) async {
        defer { turn.toolBusy = false }
        guard activeTurn === turn else { return }

        if pauseFlag.isPaused() {
            let err = DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
            try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: err.localizedDescription, imageDataURL: nil))
            abortTurn(turn, reason: "stopped: \(err.localizedDescription)", errorToThrow: turn.logs.isEmpty ? err : nil)
            return
        }
        if Date() >= turn.deadline || Task.isCancelled {
            try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: "Timed out", imageDataURL: nil))
            abortTurn(turn, reason: "timed out", errorToThrow: nil)
            return
        }

        turn.round += 1
        if turn.round > turn.maxRounds {
            try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: "Reached max_steps limit", imageDataURL: nil))
            abortTurn(turn, reason: "reached max_steps (\(turn.maxRounds))", errorToThrow: nil)
            return
        }

        let parsed = CodexProtocol.parseToolCall(params: params)
        if let parseErr = parsed.error {
            try? writeJSON(CodexProtocol.buildToolResultResponse(
                id: rpcID,
                success: false,
                text: "Nothing ran: \(parseErr)",
                imageDataURL: nil
            ))
            return
        }

        let actStart = Date()
        var details: [String] = []
        var ok = true
        var errText: String?
        var remainingTypeChars = Self.maxTypeCharsPerBatch
        var remainingWaitMS = Self.maxWaitMSPerBatch

        do {
            let frameForCoords = turn.lastCaptureFrame
            for step in parsed.steps {
                if Task.isCancelled || activeTurn !== turn { return }
                if Date() >= turn.deadline {
                    try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: "Timed out", imageDataURL: nil))
                    abortTurn(turn, reason: "timed out", errorToThrow: nil)
                    return
                }
                if pauseFlag.isPaused() {
                    throw DesktopError.forbidden("desktop control is paused")
                }

                // Enforce scoped app lock before EVERY step (a prior click could have switched focus).
                if turn.lockToTargetApp, let locked = turn.targetApp {
                    try await verifyLockedAppForStep(step, lockedApp: locked, lockedBundleID: turn.lockedBundleID)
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
                            if let ocrHit = try await controller.findTextLabelPoint(query: label, app: turn.targetApp) {
                                targetPoint = ocrHit.point
                                details.append("ocr(\"\(ocrHit.matchedText)\")")
                            }
                        } catch let err as DesktopError where err.statusCode == 403 {
                            throw err
                        } catch {
                            // Fall back to normalized coords if OCR missed.
                        }
                    }
                    if targetPoint == nil, let xn = step.x, let yn = step.y, let frame = frameForCoords {
                        targetPoint = GeminiLiveProtocol.normalizedToScreenPoint(xNorm: xn, yNorm: yn, captureFrame: frame)
                    }
                    guard let pt = targetPoint else {
                        throw DesktopError.notFound("could not locate target for \(action); pass exact visible label or valid 0-1000 x,y")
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
                    let txt = step.text ?? ""
                    guard txt.count <= remainingTypeChars else {
                        throw DesktopError.badRequest("type text exceeds \(Self.maxTypeCharsPerBatch) total chars per batch")
                    }
                    remainingTypeChars -= txt.count
                    let res = try await controller.act(ActRequestDTO(steps: [
                        ActionStepDTO(action: "type", text: txt),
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
                    guard ms <= remainingWaitMS else {
                        throw DesktopError.badRequest("wait exceeds \(Self.maxWaitMSPerBatch)ms total wait budget per batch")
                    }
                    remainingWaitMS -= ms
                    let res = try await controller.act(ActRequestDTO(steps: [
                        ActionStepDTO(action: "wait", ms: ms),
                    ]))
                    details.append(contentsOf: res.results.map(\.detail))

                default:
                    throw DesktopError.badRequest("unsupported desktop action '\(action)'")
                }
            }
        } catch let err as DesktopError where err.statusCode == 403 || err.statusCode == 409 {
            let actMS = elapsedMS(since: actStart)
            try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: err.localizedDescription, imageDataURL: nil))
            let hadLogs = !turn.logs.isEmpty
            if hadLogs {
                turn.logs.append(TaskStepLogDTO(
                    iteration: turn.round,
                    captureMS: 0,
                    llmMS: 0,
                    actMS: actMS,
                    usedVision: true,
                    actions: details,
                    note: "stopped: \(err.localizedDescription)"
                ))
            }
            abortTurn(turn, reason: "stopped: \(err.localizedDescription)", errorToThrow: hadLogs ? nil : err)
            return
        } catch {
            ok = false
            errText = error.localizedDescription
        }
        let actMS = elapsedMS(since: actStart)

        guard activeTurn === turn, !Task.isCancelled else { return }

        // Wait briefly for compositor repaint, then capture a fresh 33 ms warm JPEG.
        try? await Task.sleep(nanoseconds: 45_000_000)
        let capStart = Date()
        var freshURL: String?
        var unchangedNote = ""
        do {
            let shot = try await controller.screenshot(ScreenshotRequestDTO(
                scope: "window",
                app: turn.targetApp,
                maxWidth: 1024,
                quality: 0.62
            ))
            turn.lastCaptureFrame = shot.captureFrame
            if let raw = Data(base64Encoded: shot.dataBase64) {
                let digest = GeminiLiveProtocol.frameDigest(raw, frame: shot.captureFrame)
                if digest == turn.lastFrameDigest {
                    unchangedNote = "\nScreen is unchanged; refer to the previous image."
                } else {
                    turn.lastFrameDigest = digest
                    freshURL = "data:image/jpeg;base64,\(shot.dataBase64)"
                }
            } else {
                freshURL = "data:image/jpeg;base64,\(shot.dataBase64)"
            }
        } catch let err as DesktopError where err.statusCode == 403 {
            try? writeJSON(CodexProtocol.buildToolResultResponse(id: rpcID, success: false, text: err.localizedDescription, imageDataURL: nil))
            abortTurn(turn, reason: "stopped: \(err.localizedDescription)", errorToThrow: turn.logs.isEmpty ? err : nil)
            return
        } catch {
            unchangedNote = "\nScreenshot unavailable."
        }
        let capMS = elapsedMS(since: capStart) + (turn.round == 1 ? turn.initialCaptureMS : 0)

        let summaryLine = ok ? details.joined(separator: "; ") : (errText ?? "action failed")
        turn.logs.append(TaskStepLogDTO(
            iteration: turn.round,
            captureMS: capMS,
            llmMS: 0,
            actMS: actMS,
            usedVision: freshURL != nil,
            actions: details,
            note: ok ? nil : summaryLine
        ))
        guard activeTurn === turn else { return }
        turn.onProgress?(ok ? "Checking…" : summaryLine)
        try? writeJSON(CodexProtocol.buildToolResultResponse(
            id: rpcID,
            success: ok,
            text: (summaryLine.isEmpty ? "Executed" : summaryLine) + unchangedNote,
            imageDataURL: freshURL
        ))
    }

    private func verifyLockedAppForStep(
        _ step: LiveActionStep,
        lockedApp: String,
        lockedBundleID: String?
    ) async throws {
        let a = step.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if a == "open" {
            let candidate = step.app ?? ""
            if !TaskRunnerCore.appMatchesTarget(candidate: candidate, target: lockedApp, targetBundleID: lockedBundleID) {
                throw DesktopError.forbidden("refusing to open '\(candidate)' while desktop_task is scoped to app '\(lockedApp)'")
            }
            return
        }
        if a == "wait" { return }
        let st = await controller.state()
        guard let front = st.frontmostApp else {
            throw DesktopError.forbidden("refusing input while no frontmost app matches scoped app '\(lockedApp)'")
        }
        let matchesName = TaskRunnerCore.appMatchesTarget(candidate: front.name, target: lockedApp, targetBundleID: lockedBundleID)
        let matchesBundle = front.bundleID.map {
            TaskRunnerCore.appMatchesTarget(candidate: $0, target: lockedApp, targetBundleID: lockedBundleID)
        } ?? false
        if !matchesName && !matchesBundle {
            throw DesktopError.forbidden("refusing input while frontmost app '\(front.name)' does not match scoped app '\(lockedApp)'")
        }
    }

    private func abortTurn(_ targetTurn: ActiveTurnState, reason: String, errorToThrow: Error?) {
        // Guard against a late cancel/timeout from a finished turn aborting a newer turn.
        guard activeTurn === targetTurn else { return }
        targetTurn.toolTask?.cancel()
        if let turnID = targetTurn.turnID {
            let id = nextID()
            try? writeJSON([
                "id": id,
                "method": "turn/interrupt",
                "params": ["threadId": targetTurn.threadID, "turnId": turnID],
            ])
        }
        if let err = errorToThrow, targetTurn.logs.isEmpty {
            finishTurn(targetTurn, result: .failure(err))
        } else {
            finishTurn(targetTurn, result: .success(TaskResponseDTO(
                done: false,
                summary: reason,
                iterations: targetTurn.logs.count,
                totalMS: elapsedMS(since: targetTurn.startTime),
                model: selectedModel?.id ?? "codex",
                steps: targetTurn.logs
            )))
        }
    }

    private func finishTurn(_ turn: ActiveTurnState, result: Result<TaskResponseDTO, Error>) {
        guard activeTurn === turn else { return }
        activeTurn = nil
        turn.finalResult = result
        turn.toolTask?.cancel()
        if let cont = turn.continuation {
            turn.continuation = nil
            cont.resume(with: result)
        }
    }

    private func cancelIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func scheduleIdleTimer() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: (self?.idleTimeoutSeconds ?? 300) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() {
        guard !inFlight, activeTurn == nil else { return }
        stopProcess(reason: "idle timeout")
    }

    private func elapsedMS(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000.0).rounded()))
    }
}
