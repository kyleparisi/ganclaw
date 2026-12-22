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

    func testRectsIntersectForViewportCulling() {
        let vp = RectDTO(x: 0, y: 25, width: 1200, height: 800)
        XCTAssertTrue(Guardrails.rectsIntersect(RectDTO(x: 10, y: 40, width: 100, height: 24), vp))
        XCTAssertTrue(Guardrails.rectsIntersect(RectDTO(x: -50, y: 100, width: 80, height: 40), vp))
        XCTAssertFalse(Guardrails.rectsIntersect(RectDTO(x: 100, y: -50229, width: 300, height: 24), vp))
        XCTAssertFalse(Guardrails.rectsIntersect(RectDTO(x: 1200, y: 50, width: 100, height: 24), vp))
        XCTAssertFalse(Guardrails.rectsIntersect(RectDTO(x: 10, y: 40, width: 0, height: 24), vp))
    }

    func testTaskRunnerCoreParsesPlainAndFencedDecisions() throws {
        let plain = #"{"done":false,"summary":"click search and type","steps":[{"action":"click","ref":"@e3"},{"action":"type","text":"notes\n"}]}"#
        let d1 = try TaskRunnerCore.parseDecision(from: plain)
        XCTAssertFalse(d1.done)
        XCTAssertEqual(d1.summary, "click search and type")
        XCTAssertEqual(d1.steps?.count, 2)
        XCTAssertEqual(d1.steps?[0].action, "click")
        XCTAssertEqual(d1.steps?[0].ref, "@e3")
        XCTAssertEqual(d1.steps?[1].text, "notes\n")

        let fenced = """
            ```json
            {"done": true, "summary": "Opened Notes", "steps": []}
            ```
            """
        let d2 = try TaskRunnerCore.parseDecision(from: fenced)
        XCTAssertTrue(d2.done)
        XCTAssertEqual(d2.summary, "Opened Notes")
        XCTAssertEqual(d2.steps?.count, 0)

        let withProse = "Sure! Here is the next action: {\"done\":false,\"summary\":\"need view\",\"need_screenshot\":true,\"steps\":[]} Hope that helps."
        let d3 = try TaskRunnerCore.parseDecision(from: withProse)
        XCTAssertEqual(d3.needScreenshot, true)

        XCTAssertThrowsError(try TaskRunnerCore.parseDecision(from: "not json at all"))
    }

    func testTaskRunnerCoreBuildsChatRequestAndExtractsContent() throws {
        let cfg = RunnerConfig(model: "gemini-2.5-flash-lite", apiKey: "test-key")
        let bodyData = try TaskRunnerCore.buildChatRequestBody(
            config: cfg,
            userPrompt: "GOAL: open search",
            jpegBase64: "AAAA"
        )
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(obj["model"] as? String, "gemini-2.5-flash-lite")
        XCTAssertEqual(obj["reasoning_effort"] as? String, "none")

        let localCfg = RunnerConfig(model: "qwen2.5-vl-7b", apiKey: nil)
        let localData = try TaskRunnerCore.buildChatRequestBody(
            config: localCfg,
            userPrompt: "GOAL: test",
            jpegBase64: nil
        )
        let localObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: localData) as? [String: Any])
        XCTAssertNil(localObj["reasoning_effort"])

        let respJSON = Data(#"{"choices":[{"message":{"content":"{\"done\":true,\"summary\":\"ok\"}"}}]}"#.utf8)
        let content = try TaskRunnerCore.extractChatContent(from: respJSON)
        let decision = try TaskRunnerCore.parseDecision(from: content)
        XCTAssertTrue(decision.done)
        XCTAssertEqual(decision.summary, "ok")

        XCTAssertEqual(TaskRunnerCore.clampMaxSteps(nil), 12)
        XCTAssertEqual(TaskRunnerCore.clampMaxSteps(0), 1)
        XCTAssertEqual(TaskRunnerCore.clampMaxSteps(99), 25)
        XCTAssertEqual(TaskRunnerCore.clampTimeoutMS(nil), 90_000)
        XCTAssertEqual(TaskRunnerCore.clampTimeoutMS(100), 5_000)
        XCTAssertEqual(TaskRunnerCore.clampTimeoutMS(999_999), 150_000)

        // Content returned as an array of text blocks.
        let arrayRespJSON = Data(#"{"choices":[{"message":{"content":[{"type":"text","text":"{\"done\":true,\"summary\":\"from array\"}"}]}}]}"#.utf8)
        let arrayContent = try TaskRunnerCore.extractChatContent(from: arrayRespJSON)
        let arrayDecision = try TaskRunnerCore.parseDecision(from: arrayContent)
        XCTAssertTrue(arrayDecision.done)
        XCTAssertEqual(arrayDecision.summary, "from array")
    }

    func testTaskRunnerCoreSecurityHelpersAndSensitiveWindowFiltering() {
        // Remote plain HTTP must be rejected; HTTPS and loopback HTTP are allowed.
        XCTAssertNil(TaskRunnerCore.validateEndpointURL("http://api.example.com/v1/chat/completions"))
        XCTAssertNil(TaskRunnerCore.validateEndpointURL("ftp://127.0.0.1/v1"))
        let https = TaskRunnerCore.validateEndpointURL("https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
        XCTAssertNotNil(https)
        XCTAssertEqual(https?.isLoopback, false)
        let local = TaskRunnerCore.validateEndpointURL("http://127.0.0.1:8000/v1/chat/completions")
        XCTAssertNotNil(local)
        XCTAssertEqual(local?.isLoopback, true)

        // Error previews redact echoed Bearer tokens and handle truncated UTF-8 lossily.
        var badUTF8 = Data("invalid auth: Bearer sk-secret-12345 ".utf8)
        badUTF8.append(contentsOf: [0xF0, 0x9F]) // truncated 4-byte emoji
        let preview = TaskRunnerCore.sanitizeErrorPreview(badUTF8)
        XCTAssertFalse(preview.contains("sk-secret-12345"))
        XCTAssertTrue(preview.contains("Bearer [REDACTED]"))

        // Target app matching locks tasks to the requested app.
        XCTAssertTrue(TaskRunnerCore.appMatchesTarget(candidate: "Notes", target: "notes", targetBundleID: "com.apple.Notes"))
        XCTAssertTrue(TaskRunnerCore.appMatchesTarget(candidate: "com.apple.Notes", target: "Notes", targetBundleID: "com.apple.Notes"))
        XCTAssertFalse(TaskRunnerCore.appMatchesTarget(candidate: "Terminal", target: "Notes", targetBundleID: "com.apple.Notes"))

        // Sensitive windows are stripped from prompts sent to external models.
        let prompt = TaskRunnerCore.buildUserPrompt(
            goal: "Check notes",
            iteration: 1,
            maxSteps: 8,
            frontmostApp: "Notes",
            windows: [
                WindowInfoDTO(id: 1, app: "1Password", bundleID: "com.1password.1password", pid: 10, title: "Vault Item", frame: RectDTO(x: 0, y: 0, width: 500, height: 400), frontmost: false),
                WindowInfoDTO(id: 2, app: "Notes", bundleID: "com.apple.Notes", pid: 20, title: "Scratch", frame: RectDTO(x: 100, y: 50, width: 800, height: 600), frontmost: true),
            ],
            snapshot: nil,
            screenshotMeta: nil,
            history: []
        )
        XCTAssertFalse(prompt.contains("1Password"))
        XCTAssertFalse(prompt.contains("Vault Item"))
        XCTAssertTrue(prompt.contains("Notes* \"Scratch\""))
    }

    func testCanFastCropWindowRejectsOccludedNonNormalOrSpanningWindows() {
        let display = RectDTO(x: 0, y: 0, width: 1440, height: 900)
        let win = RectDTO(x: 100, y: 100, width: 800, height: 600)

        XCTAssertTrue(Guardrails.canFastCropWindow(targetFrame: win, targetLayer: 0, windowsAbove: [], display: display))
        // Non-intersecting window above is fine.
        XCTAssertTrue(Guardrails.canFastCropWindow(targetFrame: win, targetLayer: 0, windowsAbove: [RectDTO(x: 1000, y: 100, width: 300, height: 300)], display: display))
        // Small overlapping overlay (<40px) must still reject fast crop.
        XCTAssertFalse(Guardrails.canFastCropWindow(targetFrame: win, targetLayer: 0, windowsAbove: [RectDTO(x: 150, y: 150, width: 20, height: 20)], display: display))
        // Non-normal window layer must reject fast crop.
        XCTAssertFalse(Guardrails.canFastCropWindow(targetFrame: win, targetLayer: 3, windowsAbove: [], display: display))
        // Window extending off display edge must reject fast crop.
        XCTAssertFalse(Guardrails.canFastCropWindow(targetFrame: RectDTO(x: 1000, y: 100, width: 800, height: 600), targetLayer: 0, windowsAbove: [], display: display))
    }
}
