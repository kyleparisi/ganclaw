import Foundation
import XCTest
@testable import Ganclaw

private final class FakeWebSocket: WebSocketConnection, @unchecked Sendable {
    enum PingBehavior { case succeed, fail, hang }

    private let lock = NSLock()
    private var queued: [Result<Data, Error>]
    private var waitingReceive: CheckedContinuation<Data?, Error>?
    private var cancelled = false
    private var _pingCount = 0
    private var _cancelCount = 0

    let pingBehavior: PingBehavior

    var pingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _pingCount
    }

    var cancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cancelCount
    }

    init(messages: [Result<Data, Error>] = [], pingBehavior: PingBehavior = .succeed) {
        self.queued = messages
        self.pingBehavior = pingBehavior
    }

    func resume() {}

    func receiveData() async throws -> Data? {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if !queued.isEmpty {
                let next = queued.removeFirst()
                lock.unlock()
                switch next {
                case .success(let data): cont.resume(returning: data)
                case .failure(let error): cont.resume(throwing: error)
                }
                return
            }
            if cancelled {
                lock.unlock()
                cont.resume(throwing: URLError(.cancelled))
                return
            }
            waitingReceive = cont
            lock.unlock()
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        _pingCount += 1
        let isCancelled = cancelled
        lock.unlock()
        if isCancelled {
            pongReceiveHandler(URLError(.cancelled))
            return
        }
        switch pingBehavior {
        case .succeed:
            pongReceiveHandler(nil)
        case .fail:
            pongReceiveHandler(URLError(.networkConnectionLost))
        case .hang:
            break
        }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        _cancelCount += 1
        cancelled = true
        let cont = waitingReceive
        waitingReceive = nil
        lock.unlock()
        cont?.resume(throwing: URLError(.cancelled))
    }
}

@MainActor
final class EventStreamTests: XCTestCase {
    private let helloData = Data(#"{"type":"hello"}"#.utf8)
    private let client = APIClient(baseURL: URL(string: "https://example.com")!, token: "example-token")

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testKeepAliveCancelsHalfOpenSocketAndReconnects() async {
        let hello = helloData
        let first = FakeWebSocket(messages: [.success(hello)], pingBehavior: .hang)
        let second = FakeWebSocket(messages: [.success(hello)], pingBehavior: .succeed)
        var sockets = [first, second]
        var created = 0

        let stream = EventStream(
            pingInterval: .milliseconds(40),
            pingTimeout: .milliseconds(50),
            verifyTimeout: .milliseconds(50),
            verifyGrace: .zero,
            initialBackoff: .milliseconds(20),
            maxBackoff: .milliseconds(100),
            makeSocket: { _ in
                created += 1
                return sockets.isEmpty ? FakeWebSocket(messages: [.success(hello)]) : sockets.removeFirst()
            }
        )
        defer { stream.disconnect() }

        var statuses: [EventStream.Status] = []
        var helloCount = 0
        stream.onStatus = { statuses.append($0) }
        stream.onEvent = { if $0.type == "hello" { helloCount += 1 } }

        stream.connect(client)

        let reconnected = await waitUntil { helloCount >= 2 && created == 2 }
        XCTAssertTrue(reconnected, "half-open socket should time out on keepalive ping and reconnect")
        XCTAssertGreaterThanOrEqual(first.pingCount, 1)
        XCTAssertGreaterThanOrEqual(first.cancelCount, 1)
        if let firstConnectedIdx = statuses.firstIndex(of: .connected) {
            XCTAssertTrue(statuses.dropFirst(firstConnectedIdx + 1).contains(.disconnected), "keepalive timeout should transition to disconnected before reconnecting")
        } else {
            XCTFail("expected at least one connected status")
        }
        XCTAssertEqual(statuses.last, .connected)
    }

    func testVerifyConnectionImmediatelyDetectsDeadSocketAndReconnects() async {
        let hello = helloData
        let first = FakeWebSocket(messages: [.success(hello)], pingBehavior: .hang)
        let second = FakeWebSocket(messages: [.success(hello)], pingBehavior: .succeed)
        var sockets = [first, second]
        var created = 0

        // Long keepalive interval and long backoff so recovery can only come from verifyConnection().
        let stream = EventStream(
            pingInterval: .seconds(60),
            pingTimeout: .seconds(10),
            verifyTimeout: .milliseconds(40),
            verifyGrace: .zero,
            initialBackoff: .seconds(60),
            maxBackoff: .seconds(60),
            makeSocket: { _ in
                created += 1
                return sockets.isEmpty ? FakeWebSocket(messages: [.success(hello)]) : sockets.removeFirst()
            }
        )
        defer { stream.disconnect() }

        var helloCount = 0
        stream.onEvent = { if $0.type == "hello" { helloCount += 1 } }
        stream.connect(client)

        let firstConnected = await waitUntil { helloCount == 1 }
        XCTAssertTrue(firstConnected)

        // Rapid repeated calls coalesce into a single probe ping.
        stream.verifyConnection()
        stream.verifyConnection()
        stream.verifyConnection()

        let recovered = await waitUntil { helloCount == 2 && created == 2 }
        XCTAssertTrue(recovered, "verifyConnection should probe dead socket and reconnect without waiting for backoff")
        XCTAssertEqual(first.pingCount, 1)
    }

    func testVerifyConnectionSkipsProbeWithinGraceWindow() async {
        let hello = helloData
        let socket = FakeWebSocket(messages: [.success(hello)], pingBehavior: .succeed)

        let stream = EventStream(
            pingInterval: .seconds(60),
            pingTimeout: .seconds(10),
            verifyTimeout: .milliseconds(40),
            verifyGrace: .seconds(30),
            initialBackoff: .seconds(60),
            maxBackoff: .seconds(60),
            makeSocket: { _ in socket }
        )
        defer { stream.disconnect() }

        var helloCount = 0
        stream.onEvent = { if $0.type == "hello" { helloCount += 1 } }
        stream.connect(client)

        let connected = await waitUntil { helloCount == 1 }
        XCTAssertTrue(connected)

        stream.verifyConnection()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(socket.pingCount, 0, "freshly active socket should not be re-probed within verifyGrace")
    }

    func testVerifyConnectionWakesUpBackoffSleep() async {
        let hello = helloData
        let failing = FakeWebSocket(messages: [.failure(URLError(.notConnectedToInternet))])
        let healthy = FakeWebSocket(messages: [.success(hello)], pingBehavior: .succeed)
        var sockets = [failing, healthy]
        var created = 0

        let stream = EventStream(
            pingInterval: .seconds(60),
            pingTimeout: .seconds(10),
            verifyTimeout: .milliseconds(40),
            verifyGrace: .zero,
            initialBackoff: .seconds(60),
            maxBackoff: .seconds(60),
            makeSocket: { _ in
                created += 1
                return sockets.isEmpty ? FakeWebSocket(messages: [.success(hello)]) : sockets.removeFirst()
            }
        )
        defer { stream.disconnect() }

        var statuses: [EventStream.Status] = []
        var helloCount = 0
        stream.onStatus = { statuses.append($0) }
        stream.onEvent = { if $0.type == "hello" { helloCount += 1 } }
        stream.connect(client)

        let enteredBackoff = await waitUntil {
            created == 1 && Array(statuses.suffix(2)) == [.connecting, .disconnected]
        }
        XCTAssertTrue(enteredBackoff)

        stream.verifyConnection()

        let recovered = await waitUntil { helloCount == 1 && created == 2 }
        XCTAssertTrue(recovered, "verifyConnection should cancel backoff sleep and reconnect immediately")
    }

    func testDisconnectDuringInFlightProbeDoesNotReconnect() async {
        let hello = helloData
        let hanging = FakeWebSocket(messages: [.success(hello)], pingBehavior: .hang)
        var created = 0

        let stream = EventStream(
            pingInterval: .seconds(60),
            pingTimeout: .seconds(10),
            verifyTimeout: .milliseconds(60),
            verifyGrace: .zero,
            initialBackoff: .milliseconds(10),
            maxBackoff: .milliseconds(50),
            makeSocket: { _ in
                created += 1
                return hanging
            }
        )
        defer { stream.disconnect() }

        var statuses: [EventStream.Status] = []
        var helloCount = 0
        stream.onStatus = { statuses.append($0) }
        stream.onEvent = { if $0.type == "hello" { helloCount += 1 } }
        stream.connect(client)

        let connected = await waitUntil { helloCount == 1 }
        XCTAssertTrue(connected)

        stream.verifyConnection()
        let pingStarted = await waitUntil { hanging.pingCount == 1 }
        XCTAssertTrue(pingStarted)

        stream.disconnect()
        let statusesAfterDisconnect = statuses.count
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(created, 1, "disconnect during an in-flight probe must not reconnect")
        XCTAssertEqual(statuses.count, statusesAfterDisconnect, "disconnect must not emit further status changes")
    }

    func testHealthyPingsKeepOriginalSocketOpen() async {
        let healthy = FakeWebSocket(messages: [.success(helloData)], pingBehavior: .succeed)
        var created = 0

        let stream = EventStream(
            pingInterval: .milliseconds(30),
            pingTimeout: .milliseconds(80),
            verifyTimeout: .milliseconds(80),
            verifyGrace: .zero,
            initialBackoff: .milliseconds(20),
            maxBackoff: .milliseconds(100),
            makeSocket: { _ in
                created += 1
                return healthy
            }
        )
        defer { stream.disconnect() }

        var helloCount = 0
        stream.onEvent = { if $0.type == "hello" { helloCount += 1 } }
        stream.connect(client)

        let pinged = await waitUntil { helloCount == 1 && healthy.pingCount >= 2 }
        XCTAssertTrue(pinged)
        XCTAssertEqual(created, 1)
        XCTAssertEqual(healthy.cancelCount, 0)
    }
}
