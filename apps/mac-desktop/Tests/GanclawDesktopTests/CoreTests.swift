import Foundation
import GanclawDesktopCore
import XCTest

final class CoreTests: XCTestCase {
    func testHTTPCodecParsesPipelinedKeepAliveRequests() {
        let raw = "GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:9444\r\n\r\n" +
            "POST /v1/act HTTP/1.1\r\nHost: 127.0.0.1:9444\r\nContent-Type: application/json\r\nAuthorization: Bearer tok123\r\nContent-Length: 12\r\n\r\n{\"steps\":[]}"
        let data = Data(raw.utf8)

        let first = HTTPCodec.parseRequest(from: data)
        guard case .request(let req1, let consumed1) = first else {
            return XCTFail("expected first request")
        }
        XCTAssertEqual(req1.method, "GET")
        XCTAssertEqual(req1.path, "/v1/health")
        XCTAssertFalse(req1.wantsClose)
        XCTAssertTrue(req1.isValidLoopbackHost)
        XCTAssertFalse(req1.hasOriginHeader)

        let rest = Data(data.dropFirst(consumed1))
        let second = HTTPCodec.parseRequest(from: rest)
        guard case .request(let req2, let consumed2) = second else {
            return XCTFail("expected second request")
        }
        XCTAssertEqual(req2.method, "POST")
        XCTAssertEqual(req2.path, "/v1/act")
        XCTAssertEqual(req2.bearerToken, "tok123")
        XCTAssertTrue(req2.isJSONContentType)
        XCTAssertEqual(String(data: req2.body, encoding: .utf8), "{\"steps\":[]}")
        XCTAssertEqual(consumed2, rest.count)
    }

    func testHTTPCodecRejectsDuplicateOrSignedContentLengthAndChecksHostOrigin() {
        let dup = Data("POST /v1/act HTTP/1.1\r\nHost: 127.0.0.1:9444\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}".utf8)
        guard case .invalid = HTTPCodec.parseRequest(from: dup) else {
            return XCTFail("expected duplicate Content-Length to be rejected")
        }

        let signed = Data("POST /v1/act HTTP/1.1\r\nHost: 127.0.0.1:9444\r\nContent-Length: +2\r\n\r\n{}".utf8)
        guard case .invalid = HTTPCodec.parseRequest(from: signed) else {
            return XCTFail("expected signed Content-Length to be rejected")
        }

        let http10 = Data("GET /v1/health HTTP/1.0\r\nHost: evil.example\r\nOrigin: https://evil.example\r\n\r\n".utf8)
        guard case .request(let req, _) = HTTPCodec.parseRequest(from: http10) else {
            return XCTFail("expected HTTP/1.0 request")
        }
        XCTAssertTrue(req.wantsClose)
        XCTAssertTrue(req.hasOriginHeader)
        XCTAssertFalse(req.isValidLoopbackHost)

        // Reverse SSH tunnels may forward a different remote port than the local listener port.
        let mismatchedPort = HTTPRequest(method: "GET", path: "/v1/state", headers: ["host": "127.0.0.1:9555"], body: Data())
        XCTAssertTrue(mismatchedPort.isValidLoopbackHost)
        let localhostPort = HTTPRequest(method: "GET", path: "/v1/state", headers: ["host": "localhost:19444"], body: Data())
        XCTAssertTrue(localhostPort.isValidLoopbackHost)
        let badPort = HTTPRequest(method: "GET", path: "/v1/state", headers: ["host": "127.0.0.1:abc"], body: Data())
        XCTAssertFalse(badPort.isValidLoopbackHost)
        let zeroPort = HTTPRequest(method: "GET", path: "/v1/state", headers: ["host": "127.0.0.1:0"], body: Data())
        XCTAssertFalse(zeroPort.isValidLoopbackHost)
    }

    func testHTTPCodecWaitsForIncompleteBody() {
        let partial = Data("POST /v1/act HTTP/1.1\r\nHost: 127.0.0.1:9444\r\nContent-Length: 20\r\n\r\n{\"a\":1}".utf8)
        XCTAssertEqual(HTTPCodec.parseRequest(from: partial), .incomplete)
    }

    func testGuardrailsBlocksPasswordManagersSecureFieldsAndConcealedPasteboard() {
        XCTAssertTrue(Guardrails.isSensitiveApp(name: "Passwords", bundleID: "com.apple.Passwords"))
        XCTAssertTrue(Guardrails.isSensitiveApp(name: "1Password", bundleID: nil))
        XCTAssertFalse(Guardrails.isSensitiveApp(name: "Xcode", bundleID: "com.apple.dt.Xcode"))

        XCTAssertTrue(Guardrails.isSecureField(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(Guardrails.isSecureField(role: "AXTextField", subrole: nil))

        XCTAssertTrue(Guardrails.isSensitivePasteboard(types: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]))
        XCTAssertTrue(Guardrails.isSensitivePasteboard(types: ["org.nspasteboard.TransientType"]))
        XCTAssertFalse(Guardrails.isSensitivePasteboard(types: ["public.utf8-plain-text"]))

        XCTAssertTrue(Guardrails.tokensMatch("abc123", "abc123"))
        XCTAssertFalse(Guardrails.tokensMatch("abc123", "abc124"))
        XCTAssertFalse(Guardrails.tokensMatch("abc", "abcd"))
    }

    func testClampRegionToDisplayReducesWidthWhenOriginExtendsPastEdge() {
        let display = RectDTO(x: 0, y: 0, width: 1440, height: 900)
        let region = RectDTO(x: -50, y: -20, width: 200, height: 100)
        let clamped = Guardrails.clampRegionToDisplay(region: region, display: display)
        XCTAssertEqual(clamped?.local, RectDTO(x: 0, y: 0, width: 150, height: 80))
        XCTAssertEqual(clamped?.global, RectDTO(x: 0, y: 0, width: 150, height: 80))

        let outside = RectDTO(x: -200, y: -200, width: 50, height: 50)
        XCTAssertNil(Guardrails.clampRegionToDisplay(region: outside, display: display))
    }

    func testComputeCaptureDimensionsKeepsOneToOneUnderMaxWidth() {
        let d1 = Guardrails.computeCaptureDimensions(frameWidth: 1200, frameHeight: 800, maxWidth: 1440)
        XCTAssertEqual(d1.width, 1200)
        XCTAssertEqual(d1.height, 800)
        XCTAssertEqual(d1.scaleX, 1.0, accuracy: 0.0001)
        XCTAssertEqual(d1.scaleY, 1.0, accuracy: 0.0001)

        let d2 = Guardrails.computeCaptureDimensions(frameWidth: 2560, frameHeight: 1440, maxWidth: 1280)
        XCTAssertEqual(d2.width, 1280)
        XCTAssertEqual(d2.height, 720)
        XCTAssertEqual(d2.scaleX, 2.0, accuracy: 0.0001)
        XCTAssertEqual(d2.scaleY, 2.0, accuracy: 0.0001)
    }

    func testKeyCodesAndModifiers() throws {
        XCTAssertEqual(KeyCodes.keyCode(for: "return"), 0x24)
        XCTAssertEqual(KeyCodes.keyCode(for: "CMD"), nil)
        XCTAssertEqual(KeyCodes.keyCode(for: "L"), 0x25)
        XCTAssertEqual(KeyCodes.keyCode(for: "escape"), 0x35)

        let flags = try KeyCodes.modifierFlags(for: ["cmd", "shift"])
        XCTAssertTrue(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskShift))

        XCTAssertThrowsError(try KeyCodes.modifierFlags(for: ["bogus"]))
    }

    func testTreeFormatterFormatsCompactElementLine() {
        let el = SnapshotElementDTO(
            ref: "@e3",
            role: "AXTextField",
            title: "Search",
            value: "hello",
            enabled: true,
            focused: true,
            frame: RectDTO(x: 100.4, y: 44.2, width: 200.0, height: 24.0)
        )
        let line = TreeFormatter.formatLine(depth: 1, element: el)
        XCTAssertEqual(line, "  @e3 [AXTextField] \"Search\" val=\"hello\" focused (100,44 200x24)")
    }
}
