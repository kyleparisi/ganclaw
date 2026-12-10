import Foundation

/// Minimal WebSocket surface used by `EventStream`, wrapped so tests can drive
/// half-open sockets, ping timeouts, and reconnects deterministically.
protocol WebSocketConnection: AnyObject {
    func resume()
    func receiveData() async throws -> Data?
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

private final class URLSessionSocket: WebSocketConnection {
    let task: URLSessionWebSocketTask

    init(_ task: URLSessionWebSocketTask) {
        self.task = task
    }

    func resume() { task.resume() }

    func receiveData() async throws -> Data? {
        switch try await task.receive() {
        case .string(let s): return Data(s.utf8)
        case .data(let d): return d
        @unknown default: return nil
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        task.sendPing(pongReceiveHandler: pongReceiveHandler)
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
    }
}

/// Ensures a `sendPing` continuation resolves at most once across pong,
/// timeout, and task cancellation without leaking its timeout task.
private final class PingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?
    private var settled: Bool?
    private var timer: Task<Void, Never>?

    func attach(_ cont: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if let settled {
            lock.unlock()
            cont.resume(returning: settled)
            return
        }
        self.cont = cont
        lock.unlock()
    }

    func setTimer(_ timer: Task<Void, Never>) {
        lock.lock()
        if settled != nil {
            lock.unlock()
            timer.cancel()
            return
        }
        self.timer = timer
        lock.unlock()
    }

    @discardableResult
    func resolve(_ value: Bool) -> Bool {
        lock.lock()
        guard settled == nil else {
            lock.unlock()
            return false
        }
        settled = value
        let c = cont
        cont = nil
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
        c?.resume(returning: value)
        return true
    }
}

/// Keeps a WebSocket to /app/v1/events open, reconnecting with backoff.
/// Periodic client pings detect silently half-open sockets (e.g. after sleep,
/// network changes, or proxy drops) where `receive()` would otherwise hang
/// indefinitely while appearing connected.
/// Events and connection changes are delivered on the main actor.
@MainActor
final class EventStream {
    enum Status: String, Codable { case disconnected, connecting, connected }

    var onEvent: (ServerEvent) -> Void = { _ in }
    var onStatus: (Status) -> Void = { _ in }

    private var client: APIClient?
    private var socket: WebSocketConnection?
    private var status: Status = .disconnected
    private var loop: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var probeID: UUID?
    private var retrySleepTask: Task<Void, Never>?
    private var lastActivityAt: ContinuousClock.Instant?
    private var forceImmediateReconnect = false
    private var generation = 0

    private let pingInterval: Duration
    private let pingTimeout: Duration
    private let verifyTimeout: Duration
    private let verifyGrace: Duration
    private let initialBackoff: Duration
    private let maxBackoff: Duration
    private let makeSocket: (APIClient) -> WebSocketConnection

    init(
        pingInterval: Duration = .seconds(20),
        pingTimeout: Duration = .seconds(10),
        verifyTimeout: Duration = .seconds(5),
        verifyGrace: Duration = .seconds(2),
        initialBackoff: Duration = .seconds(1),
        maxBackoff: Duration = .seconds(30),
        makeSocket: @escaping (APIClient) -> WebSocketConnection = { client in
            URLSessionSocket(client.session.webSocketTask(with: client.eventsRequest()))
        }
    ) {
        self.pingInterval = pingInterval
        self.pingTimeout = pingTimeout
        self.verifyTimeout = verifyTimeout
        self.verifyGrace = verifyGrace
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.makeSocket = makeSocket
    }

    func connect(_ client: APIClient) {
        disconnect()
        self.client = client
        generation += 1
        let gen = generation
        loop = Task { [weak self] in await self?.run(gen) }
    }

    func disconnect() {
        generation += 1
        client = nil
        lastActivityAt = nil
        forceImmediateReconnect = false
        loop?.cancel()
        loop = nil
        pingTask?.cancel()
        pingTask = nil
        probeTask?.cancel()
        probeTask = nil
        probeID = nil
        retrySleepTask?.cancel()
        retrySleepTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        setStatus(.disconnected)
    }

    /// Probes an apparently connected socket (or cuts short a reconnect
    /// backoff sleep) so app activation, sleep wake, and message sends recover
    /// quickly from silent WebSocket drops.
    func verifyConnection() {
        guard client != nil else { return }
        if let sleeper = retrySleepTask {
            sleeper.cancel()
            return
        }
        guard status == .connected, let conn = socket, probeTask == nil else { return }
        if let lastActivityAt, ContinuousClock.now - lastActivityAt < verifyGrace {
            return
        }
        let gen = generation
        let id = UUID()
        probeID = id
        probeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.probeID == id {
                    self.probeTask = nil
                    self.probeID = nil
                }
            }
            let ok = await self.ping(conn, timeout: self.verifyTimeout)
            guard !Task.isCancelled, gen == self.generation, self.socket === conn else { return }
            if ok {
                self.lastActivityAt = ContinuousClock.now
            } else {
                // User-triggered/wake probes skip the initial backoff wait for instant recovery.
                self.forceImmediateReconnect = true
                conn.cancel(with: .abnormalClosure, reason: nil)
            }
        }
    }

    private func setStatus(_ next: Status) {
        status = next
        onStatus(next)
    }

    private func run(_ gen: Int) async {
        var backoff = initialBackoff
        while !Task.isCancelled, gen == generation, let client {
            setStatus(.connecting)
            let conn = makeSocket(client)
            socket = conn
            conn.resume()
            var gotHello = false
            do {
                while !Task.isCancelled, gen == generation {
                    guard let data = try await conn.receiveData() else { continue }
                    lastActivityAt = ContinuousClock.now
                    guard let event = try? JSON.decoder.decode(ServerEvent.self, from: data) else { continue }
                    if event.type == "hello" {
                        gotHello = true
                        backoff = initialBackoff
                        setStatus(.connected)
                        pingTask?.cancel()
                        pingTask = Task { [weak self] in
                            await self?.keepAlive(conn, gen: gen)
                        }
                    }
                    onEvent(event)
                }
            } catch {
                // Fall through to reconnect.
            }
            if gen == generation {
                pingTask?.cancel()
                pingTask = nil
                probeTask?.cancel()
                probeTask = nil
                probeID = nil
            }
            conn.cancel(with: .goingAway, reason: nil)
            if socket === conn { socket = nil }
            guard !Task.isCancelled, gen == generation else { return }
            setStatus(.disconnected)
            if forceImmediateReconnect {
                forceImmediateReconnect = false
                backoff = initialBackoff
                continue
            }
            let sleepDuration = gotHello ? initialBackoff : backoff
            let sleeper = Task<Void, Never> { _ = try? await Task.sleep(for: sleepDuration) }
            retrySleepTask = sleeper
            await withTaskCancellationHandler {
                await sleeper.value
            } onCancel: {
                sleeper.cancel()
            }
            let wokeEarly = sleeper.isCancelled
            if retrySleepTask == sleeper { retrySleepTask = nil }
            guard !Task.isCancelled, gen == generation else { return }
            if wokeEarly || gotHello {
                backoff = initialBackoff
            } else {
                backoff = min(backoff * 2, maxBackoff)
            }
        }
    }

    private func keepAlive(_ conn: WebSocketConnection, gen: Int) async {
        while !Task.isCancelled, gen == generation, socket === conn {
            do {
                try await Task.sleep(for: pingInterval)
            } catch {
                return
            }
            guard !Task.isCancelled, gen == generation, socket === conn else { return }
            let ok = await ping(conn, timeout: pingTimeout)
            guard !Task.isCancelled, gen == generation, socket === conn else { return }
            if ok {
                lastActivityAt = ContinuousClock.now
            } else {
                // Background keepalive falls through to the normal initial backoff
                // so a flapping network does not spin reconnects tightly.
                conn.cancel(with: .abnormalClosure, reason: nil)
                return
            }
        }
    }

    private func ping(_ conn: WebSocketConnection, timeout: Duration) async -> Bool {
        let gate = PingGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                gate.attach(cont)
                let timer = Task { @MainActor in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    gate.resolve(false)
                }
                gate.setTimer(timer)
                conn.sendPing { error in
                    gate.resolve(error == nil)
                }
            }
        } onCancel: {
            gate.resolve(false)
        }
    }
}
