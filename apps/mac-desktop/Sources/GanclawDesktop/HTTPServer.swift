import Foundation
import GanclawDesktopCore
import Network

/// Loopback-only HTTP/1.1 keep-alive server exposing DesktopController over 127.0.0.1.
final class LoopbackHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let token: String?
    private let controller: DesktopController
    private let queue = DispatchQueue(label: "dev.ganclaw.desktop.http", qos: .userInitiated)
    private var listener: NWListener?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let idleTimeoutSeconds: Double = 120.0

    init(port: UInt16, token: String?, controller: DesktopController) {
        self.port = port
        self.token = (token?.isEmpty == false) ? token : nil
        self.controller = controller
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

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler {
            timer.cancel()
            conn.cancel()
        }
        resetIdleTimer(timer)
        timer.resume()
        readLoop(conn: conn, buffer: Data(), timer: timer)
    }

    private func resetIdleTimer(_ timer: DispatchSourceTimer) {
        timer.schedule(deadline: .now() + idleTimeoutSeconds)
    }

    private func closeConnection(_ conn: NWConnection, timer: DispatchSourceTimer) {
        timer.cancel()
        conn.cancel()
    }

    private func readLoop(conn: NWConnection, buffer: Data, timer: DispatchSourceTimer) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else {
                timer.cancel()
                conn.cancel()
                return
            }
            if error != nil {
                self.closeConnection(conn, timer: timer)
                return
            }
            self.resetIdleTimer(timer)
            var buf = buffer
            if let chunk = content, !chunk.isEmpty {
                buf.append(chunk)
            }
            self.processBuffer(conn: conn, buffer: buf, isEOF: isComplete, timer: timer)
        }
    }

    private func processBuffer(conn: NWConnection, buffer: Data, isEOF: Bool, timer: DispatchSourceTimer) {
        switch HTTPCodec.parseRequest(from: buffer) {
        case .incomplete:
            if isEOF {
                closeConnection(conn, timer: timer)
            } else {
                readLoop(conn: conn, buffer: buffer, timer: timer)
            }
        case .invalid(let reason):
            let body = (try? encoder.encode(ErrorResponseDTO(reason))) ?? Data("{\"error\":\"bad request\"}".utf8)
            let wire = HTTPCodec.encodeResponse(status: 400, reason: "Bad Request", body: body, keepAlive: false)
            conn.send(content: wire, completion: .contentProcessed { _ in
                self.closeConnection(conn, timer: timer)
            })
        case .request(let req, let consumed):
            let remainder = Data(buffer.dropFirst(consumed))
            let hasMoreBuffered = !remainder.isEmpty
            let keepAlive = !req.wantsClose && (!isEOF || hasMoreBuffered)
            Task { [weak self] in
                guard let self else {
                    timer.cancel()
                    conn.cancel()
                    return
                }
                let wire = await self.dispatch(req, keepAlive: keepAlive)
                self.queue.async {
                    self.resetIdleTimer(timer)
                    conn.send(content: wire, completion: .contentProcessed { sendErr in
                        if sendErr != nil || req.wantsClose {
                            self.closeConnection(conn, timer: timer)
                            return
                        }
                        if !remainder.isEmpty {
                            self.processBuffer(conn: conn, buffer: remainder, isEOF: isEOF, timer: timer)
                        } else if isEOF {
                            self.closeConnection(conn, timer: timer)
                        } else {
                            self.readLoop(conn: conn, buffer: Data(), timer: timer)
                        }
                    })
                }
            }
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
