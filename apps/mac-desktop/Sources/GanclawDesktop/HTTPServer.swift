import Foundation
import GanclawDesktopCore
import Network

/// Loopback-only HTTP/1.1 keep-alive server exposing DesktopController over 127.0.0.1.
final class LoopbackHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let token: String?
    private let controller: DesktopController
    private let taskRunner: (any DesktopTaskExecuting)?
    private let queue = DispatchQueue(label: "dev.ganclaw.desktop.http", qos: .userInitiated)
    private var listener: NWListener?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let idleTimeoutSeconds: Double = 180.0

    init(port: UInt16, token: String?, controller: DesktopController, taskRunner: (any DesktopTaskExecuting)? = nil) {
        self.port = port
        self.token = (token?.isEmpty == false) ? token : nil
        self.controller = controller
        self.taskRunner = taskRunner
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw DesktopError.badRequest("invalid port \(port)")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                fputs("ganclaw-desktop: listening on http://127.0.0.1:\(self.port)\n", stderr)
            case .failed(let err):
                fputs("ganclaw-desktop: listener failed: \(err)\n", stderr)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private final class ConnectionState: @unchecked Sendable {
        var activeTask: Task<Void, Never>?
        var closed: Bool = false
    }

    private func handleConnection(_ conn: NWConnection) {
        let state = ConnectionState()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            self?.closeConnection(conn, timer: timer, state: state)
        }
        conn.stateUpdateHandler = { [weak self] nwState in
            switch nwState {
            case .failed, .cancelled:
                self?.closeConnection(conn, timer: timer, state: state)
            default:
                break
            }
        }
        conn.start(queue: queue)
        resetIdleTimer(timer)
        timer.resume()
        readLoop(conn: conn, buffer: Data(), timer: timer, state: state)
    }

    private func resetIdleTimer(_ timer: DispatchSourceTimer) {
        timer.schedule(deadline: .now() + idleTimeoutSeconds)
    }

    private func pauseIdleTimer(_ timer: DispatchSourceTimer) {
        timer.schedule(deadline: .distantFuture)
    }

    private func closeConnection(_ conn: NWConnection, timer: DispatchSourceTimer, state: ConnectionState) {
        guard !state.closed else { return }
        state.closed = true
        state.activeTask?.cancel()
        state.activeTask = nil
        timer.cancel()
        conn.cancel()
    }

    private func readLoop(conn: NWConnection, buffer: Data, timer: DispatchSourceTimer, state: ConnectionState) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else {
                timer.cancel()
                conn.cancel()
                return
            }
            if error != nil || state.closed {
                self.closeConnection(conn, timer: timer, state: state)
                return
            }
            self.resetIdleTimer(timer)
            var buf = buffer
            if let chunk = content, !chunk.isEmpty {
                buf.append(chunk)
            }
            self.processBuffer(conn: conn, buffer: buf, isEOF: isComplete, timer: timer, state: state)
        }
    }

    private func processBuffer(conn: NWConnection, buffer: Data, isEOF: Bool, timer: DispatchSourceTimer, state: ConnectionState) {
        switch HTTPCodec.parseRequest(from: buffer) {
        case .incomplete:
            if isEOF {
                closeConnection(conn, timer: timer, state: state)
            } else {
                readLoop(conn: conn, buffer: buffer, timer: timer, state: state)
            }
        case .invalid(let reason):
            let body = (try? encoder.encode(ErrorResponseDTO(reason))) ?? Data("{\"error\":\"bad request\"}".utf8)
            let wire = HTTPCodec.encodeResponse(status: 400, reason: "Bad Request", body: body, keepAlive: false)
            conn.send(content: wire, completion: .contentProcessed { _ in
                self.closeConnection(conn, timer: timer, state: state)
            })
        case .request(let req, let consumed):
            let remainder = Data(buffer.dropFirst(consumed))
            let hasMoreBuffered = !remainder.isEmpty
            let keepAlive = !req.wantsClose && (!isEOF || hasMoreBuffered)
            // Suspend the idle timer while a request (e.g. multi-step /v1/task) is executing
            // so the socket is not closed mid-response.
            pauseIdleTimer(timer)
            let task = Task { [weak self] in
                guard let self else {
                    timer.cancel()
                    conn.cancel()
                    return
                }
                let wire = await self.dispatch(req, keepAlive: keepAlive)
                self.queue.async {
                    state.activeTask = nil
                    if state.closed {
                        return
                    }
                    self.resetIdleTimer(timer)
                    conn.send(content: wire, completion: .contentProcessed { sendErr in
                        if sendErr != nil || req.wantsClose || state.closed {
                            self.closeConnection(conn, timer: timer, state: state)
                            return
                        }
                        if !remainder.isEmpty {
                            self.processBuffer(conn: conn, buffer: remainder, isEOF: isEOF, timer: timer, state: state)
                        } else if isEOF {
                            self.closeConnection(conn, timer: timer, state: state)
                        } else {
                            self.readLoop(conn: conn, buffer: Data(), timer: timer, state: state)
                        }
                    })
                }
            }
            state.activeTask = task
        }
    }

    private func dispatch(_ req: HTTPRequest, keepAlive: Bool) async -> Data {
        do {
            // Defend against browser CSRF/CORS simple requests and DNS rebinding.
            if req.hasOriginHeader {
                return encodeError(status: 403, reason: "Forbidden", message: "cross-origin requests are not allowed", keepAlive: keepAlive)
            }
            if !req.isValidLoopbackHost {
                return encodeError(status: 403, reason: "Forbidden", message: "invalid Host header", keepAlive: keepAlive)
            }

            if req.method == "GET" && req.path == "/v1/health" {
                let h = controller.health()
                return encodeJSON(status: 200, reason: "OK", value: h, keepAlive: keepAlive)
            }
            if let expected = token {
                guard let provided = req.bearerToken, Guardrails.tokensMatch(provided, expected) else {
                    return encodeError(status: 401, reason: "Unauthorized", message: "missing or invalid bearer token", keepAlive: keepAlive)
                }
            }
            if req.method == "POST" && !req.body.isEmpty && !req.isJSONContentType {
                return encodeError(status: 415, reason: "Unsupported Media Type", message: "Content-Type must be application/json", keepAlive: keepAlive)
            }

            switch (req.method, req.path) {
            case ("GET", "/v1/state"):
                let out = await controller.state()
                return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)

            case ("POST", "/v1/snapshot"):
                let input: SnapshotRequestDTO = req.body.isEmpty
                    ? SnapshotRequestDTO()
                    : try decodeJSON(SnapshotRequestDTO.self, from: req.body)
                let out = try await controller.snapshot(input)
                return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)

            case ("POST", "/v1/screenshot"):
                let input: ScreenshotRequestDTO = req.body.isEmpty
                    ? ScreenshotRequestDTO()
                    : try decodeJSON(ScreenshotRequestDTO.self, from: req.body)
                let out = try await controller.screenshot(input)
                return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)

            case ("POST", "/v1/act"):
                let input = try decodeJSON(ActRequestDTO.self, from: req.body)
                let out = try await controller.act(input)
                return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)

            case ("POST", "/v1/clipboard"):
                let input = try decodeJSON(ClipboardRequestDTO.self, from: req.body)
                let out = try await controller.clipboard(input)
                return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)

            case ("POST", "/v1/task"):
                let input = try decodeJSON(TaskRequestDTO.self, from: req.body)
                if let runner = taskRunner {
                    let out = try await runner.run(input)
                    return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)
                }
                // Even without a cloud API key, serve deterministic Tier 0 local commands & Vision OCR.
                let goal = input.goal.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !goal.isEmpty else {
                    throw DesktopError.badRequest("goal must not be empty")
                }
                let targetApp = input.app?.trimmingCharacters(in: .whitespacesAndNewlines)
                let nonEmptyApp = (targetApp?.isEmpty == false) ? targetApp : nil
                let t0 = Date()
                if let appName = nonEmptyApp {
                    _ = try await controller.act(ActRequestDTO(steps: [ActionStepDTO(action: "activate", app: appName)]))
                }
                if let fast = try await controller.tryFastLocalCommand(
                    goal,
                    targetApp: nonEmptyApp,
                    lockToTargetApp: nonEmptyApp != nil
                ) {
                    let totalMS = max(1, Int((Date().timeIntervalSince(t0) * 1000.0).rounded()))
                    let out = TaskResponseDTO(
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
                    return encodeJSON(status: 200, reason: "OK", value: out, keepAlive: keepAlive)
                }
                throw DesktopError.notImplemented(
                    "desktop_task runner is not configured for open-ended tasks (pass --runner-key-file or set GANCLAW_RUNNER_KEY_FILE)"
                )

            default:
                return encodeError(status: 404, reason: "Not Found", message: "unknown route \(req.method) \(req.path)", keepAlive: keepAlive)
            }
        } catch let err as DesktopError {
            return encodeError(status: err.statusCode, reason: err.reason, message: err.localizedDescription, keepAlive: keepAlive)
        } catch {
            return encodeError(status: 500, reason: "Internal Server Error", message: error.localizedDescription, keepAlive: keepAlive)
        }
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw DesktopError.badRequest("invalid JSON body: \(error.localizedDescription)")
        }
    }

    private func encodeJSON<T: Encodable>(status: Int, reason: String, value: T, keepAlive: Bool) -> Data {
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return HTTPCodec.encodeResponse(status: status, reason: reason, body: body, keepAlive: keepAlive)
    }

    private func encodeError(status: Int, reason: String, message: String, keepAlive: Bool) -> Data {
        let body = (try? encoder.encode(ErrorResponseDTO(message))) ?? Data("{\"error\":\"error\"}".utf8)
        return HTTPCodec.encodeResponse(status: status, reason: reason, body: body, keepAlive: keepAlive)
    }
}
