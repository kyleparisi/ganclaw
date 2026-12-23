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

    func testFastCommandRouterParsesZeroLLMCommandsAndRejectsMultiStep() {
        let s1 = FastCommandRouter.parse("Hey Ganclaw, can you scroll down please?")
        XCTAssertEqual(s1?.scrollDirection, .down)
        if case .steps(let steps, _) = s1?.command {
            XCTAssertEqual(steps.first?.action, "scroll")
            XCTAssertLessThan(steps.first?.dy ?? 0, 0)
        } else {
            XCTFail("expected scroll steps")
        }

        // Follow-up "a little more" repeats remembered scroll direction.
        let s2 = FastCommandRouter.parse("a little more", lastScroll: .down)
        XCTAssertEqual(s2?.scrollDirection, .down)
        XCTAssertNil(FastCommandRouter.parse("a little more", lastScroll: nil))

        // Open app resolves aliases, strips "the ... app/application", and rejects multi-clause instructions.
        let open1 = FastCommandRouter.parse("open chrome")
        XCTAssertEqual(open1?.command, .openApp(name: "Google Chrome", summary: "Opened Google Chrome"))
        let open2 = FastCommandRouter.parse("open the mail app")
        XCTAssertEqual(open2?.command, .openApp(name: "Mail", summary: "Opened Mail"))
        let open3 = FastCommandRouter.parse("open the Chrome application")
        XCTAssertEqual(open3?.command, .openApp(name: "Google Chrome", summary: "Opened Google Chrome"))
        XCTAssertNil(FastCommandRouter.parse("open chrome and search for weather"))

        // Shortcuts and chords.
        let sc = FastCommandRouter.parse("new tab")
        if case .steps(let steps, _) = sc?.command {
            XCTAssertEqual(steps.first?.key, "t")
            XCTAssertEqual(steps.first?.modifiers, ["cmd"])
        } else {
            XCTFail("expected shortcut step")
        }

        let chord = FastCommandRouter.parse("press command shift t")
        if case .steps(let steps, _) = chord?.command {
            XCTAssertEqual(steps.first?.key, "t")
            XCTAssertEqual(steps.first?.modifiers, ["cmd", "shift"])
        } else {
            XCTFail("expected chord step")
        }

        // Type preserves original casing; natural "write ..." falls through to LLM.
        let typed = FastCommandRouter.parse("type Hello World!")
        if case .steps(let steps, _) = typed?.command {
            XCTAssertEqual(steps.first?.action, "type")
            XCTAssertEqual(steps.first?.text, "Hello World!")
        } else {
            XCTFail("expected type step")
        }
        XCTAssertNil(FastCommandRouter.parse("write an email to alex saying hello"))
        XCTAssertNil(FastCommandRouter.parse("pause"))

        // Click text strips "the" and trailing "button".
        let click = FastCommandRouter.parse("click the Reply button")
        XCTAssertEqual(click?.command, .clickText(query: "Reply", clickAction: "click", summary: "Clicked \"Reply\""))

        let dbl = FastCommandRouter.parse("double click Inbox")
        XCTAssertEqual(dbl?.command, .clickText(query: "Inbox", clickAction: "double_click", summary: "Double-clicked \"Inbox\""))
        XCTAssertNil(FastCommandRouter.parse("click Reply and type thanks"))
    }

    func testOCRMatcherConvertsVisionBottomLeftToScreenTopLeftAndRejectsAmbiguity() {
        let frame = RectDTO(x: 100, y: 50, width: 1000, height: 800)
        // Vision origin is bottom-left: y=0.80..0.85 -> midY bottom-left=0.825 -> top-left=0.175 -> screenY = 50 + 140 = 190
        let obs: [OCRObservation] = [
            OCRObservation(text: "Reply", x: 0.20, y: 0.80, width: 0.10, height: 0.05, confidence: 0.92),
            OCRObservation(text: "Save", x: 0.10, y: 0.10, width: 0.08, height: 0.04, confidence: 0.90),
            OCRObservation(text: "Save", x: 0.50, y: 0.10, width: 0.08, height: 0.04, confidence: 0.90),
            OCRObservation(text: "Delete", x: 0.10, y: 0.20, width: 0.08, height: 0.04, confidence: 0.92),
            OCRObservation(text: "Delete", x: 0.50, y: 0.20, width: 0.08, height: 0.04, confidence: 0.40),
            OCRObservation(text: "Don't Send", x: 0.60, y: 0.20, width: 0.14, height: 0.04, confidence: 0.95),
            OCRObservation(text: "File Edit View History", x: 0.05, y: 0.90, width: 0.30, height: 0.04, confidence: 0.95),
            OCRObservation(text: "WeakMatch", x: 0.30, y: 0.30, width: 0.10, height: 0.04, confidence: 0.20),
        ]

        let hit = OCRMatcher.match(query: "reply", in: obs, captureFrame: frame)
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit!.point.x, 350.0, accuracy: 0.5)
        XCTAssertEqual(hit!.point.y, 190.0, accuracy: 0.5)

        // Duplicate "Save" is ambiguous -> nil.
        XCTAssertNil(OCRMatcher.match(query: "Save", in: obs, captureFrame: frame))
        // Low-confidence duplicate "Delete" must STILL count as ambiguous -> nil.
        XCTAssertNil(OCRMatcher.match(query: "Delete", in: obs, captureFrame: frame))
        // Never substring-match "Send" against "Don't Send" or "Edit" inside a toolbar line.
        XCTAssertNil(OCRMatcher.match(query: "Send", in: obs, captureFrame: frame))
        XCTAssertNil(OCRMatcher.match(query: "Edit", in: obs, captureFrame: frame))
        // Low confidence -> ignored.
        XCTAssertNil(OCRMatcher.match(query: "WeakMatch", in: obs, captureFrame: frame))
    }

    func testGeminiLiveProtocolSetupCoordinatesAndEventParsing() throws {
        let setupData = try GeminiLiveProtocol.buildSetupMessage(model: "gemini-4-live", resumptionHandle: "h123")
        let setupObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: setupData) as? [String: Any])
        let setup = try XCTUnwrap(setupObj["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-4-live")
        let tools = try XCTUnwrap(setup["tools"] as? [[String: Any]])
        let decls = try XCTUnwrap(tools.first?["functionDeclarations"] as? [[String: Any]])
        XCTAssertNil(decls.first?["behavior"])

        let frame = RectDTO(x: 100, y: 20, width: 1000, height: 500)
        let pt = try XCTUnwrap(GeminiLiveProtocol.normalizedToScreenPoint(xNorm: 500, yNorm: 200, captureFrame: frame))
        XCTAssertEqual(pt.x, 600.0, accuracy: 0.1)
        XCTAssertEqual(pt.y, 120.0, accuracy: 0.1)
        // Out-of-range normalized coords must be rejected instead of clamped to window corners.
        XCTAssertNil(GeminiLiveProtocol.normalizedToScreenPoint(xNorm: -10, yNorm: 200, captureFrame: frame))
        XCTAssertNil(GeminiLiveProtocol.normalizedToScreenPoint(xNorm: 1200, yNorm: 200, captureFrame: frame))

        // Malformed tool call steps or unknown tool names record a decodeError instead of empty ok.
        let badToolJSON = Data(#"{"toolCall":{"functionCalls":[{"id":"c2","name":"other","args":{}},{"id":"c3","name":"desktop","args":{"steps":[{"action":"wait","ms":"bad"}]}}]}}"#.utf8)
        let badEv = try GeminiLiveProtocol.parseServerEvent(from: badToolJSON)
        XCTAssertEqual(badEv.toolCalls.count, 2)
        XCTAssertNotNil(badEv.toolCalls[0].decodeError)
        XCTAssertNotNil(badEv.toolCalls[1].decodeError)

        // Parse server event with audio, transcripts, and tool call.
        let pcmSample = Data([0x01, 0x02, 0x03, 0x04])
        let serverJSON = """
        {
          "setupComplete": {},
          "serverContent": {
            "inputTranscription": {"text": "click reply"},
            "outputTranscription": {"text": "Done."},
            "interrupted": false,
            "turnComplete": true,
            "modelTurn": {
              "parts": [
                {"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": "\(pcmSample.base64EncodedString())"}}
              ]
            }
          },
          "toolCall": {
            "functionCalls": [
              {"id": "c1", "name": "desktop", "args": {"steps": [{"action": "click", "label": "Reply", "x": 250, "y": 400}]}}
            ]
          }
        }
        """
        let ev = try GeminiLiveProtocol.parseServerEvent(from: Data(serverJSON.utf8))
        XCTAssertTrue(ev.ready)
        XCTAssertEqual(ev.inputTranscript, "click reply")
        XCTAssertEqual(ev.outputTranscript, "Done.")
        XCTAssertTrue(ev.turnComplete)
        XCTAssertEqual(ev.audioChunks24k, [pcmSample])
        XCTAssertEqual(ev.toolCalls.count, 1)
        XCTAssertEqual(ev.toolCalls[0].id, "c1")
        XCTAssertEqual(ev.toolCalls[0].steps.first?.label, "Reply")
        XCTAssertEqual(ev.toolCalls[0].steps.first?.x, 250)

        // Frame digest changes when pixels or frame bounds change.
        let d1 = GeminiLiveProtocol.frameDigest(Data(repeating: 0xAA, count: 64), frame: frame)
        let d2 = GeminiLiveProtocol.frameDigest(Data(repeating: 0xAA, count: 64), frame: frame)
        let d3 = GeminiLiveProtocol.frameDigest(Data(repeating: 0xBB, count: 64), frame: frame)
        XCTAssertEqual(d1, d2)
        XCTAssertNotEqual(d1, d3)
    }

    func testCodexProtocolLocatorModelSelectionEnvSanitizationAndToolParsing() throws {
        // Binary locator prefers explicit path, falls back to bundled ChatGPT.app CodexCLI.
        let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let found = CodexBinaryLocator.locate(
            explicitPath: nil,
            homeDir: "/Users/test",
            envPath: "/usr/bin",
            isExecutable: { $0 == bundled }
        )
        XCTAssertEqual(found, bundled)

        let explicit = CodexBinaryLocator.locate(
            explicitPath: "/custom/bin/codex",
            homeDir: "/Users/test",
            envPath: "",
            isExecutable: { $0 == "/custom/bin/codex" || $0 == bundled }
        )
        XCTAssertEqual(explicit, "/custom/bin/codex")

        // Missing explicit path must return nil instead of silently falling back.
        let missingExplicit = CodexBinaryLocator.locate(
            explicitPath: "/nonexistent/codex",
            homeDir: "/Users/test",
            envPath: "",
            isExecutable: { $0 == bundled }
        )
        XCTAssertNil(missingExplicit)

        // Relative PATH entries (like ".") must never be searched.
        let candidates = CodexBinaryLocator.candidatePaths(homeDir: "/Users/test", envPath: ".:relative/dir:/opt/custom/bin")
        XCTAssertFalse(candidates.contains("./codex"))
        XCTAssertFalse(candidates.contains("relative/dir/codex"))
        XCTAssertTrue(candidates.contains("/opt/custom/bin/codex"))

        // Child env allowlist strips API keys, base URL overrides, and cloud secrets.
        let cleanEnv = CodexProtocol.sanitizedChildEnvironment(from: [
            "PATH": "/usr/bin",
            "HOME": "/Users/test",
            "OPENAI_API_KEY": "sk-secret",
            "OPENAI_BASE_URL": "https://evil.example",
            "AWS_SECRET_ACCESS_KEY": "aws-secret",
            "GEMINI_API_KEY": "gm-secret",
            "GANCLAW_DESKTOP_TOKEN": "tok-secret",
            "GANCLAW_RUNNER_KEY_FILE": "/tmp/key",
        ])
        XCTAssertEqual(cleanEnv["PATH"], "/usr/bin")
        XCTAssertEqual(cleanEnv["HOME"], "/Users/test")
        XCTAssertNil(cleanEnv["OPENAI_API_KEY"])
        XCTAssertNil(cleanEnv["OPENAI_BASE_URL"])
        XCTAssertNil(cleanEnv["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(cleanEnv["GEMINI_API_KEY"])
        XCTAssertNil(cleanEnv["GANCLAW_DESKTOP_TOKEN"])
        XCTAssertNil(cleanEnv["GANCLAW_RUNNER_KEY_FILE"])

        // Fail-closed item/started filter blocks shell/file/MCP/web items.
        XCTAssertTrue(CodexProtocol.isAllowedStartedItemType("agentMessage"))
        XCTAssertTrue(CodexProtocol.isAllowedStartedItemType("dynamicToolCall"))
        XCTAssertFalse(CodexProtocol.isAllowedStartedItemType("commandExecution"))
        XCTAssertFalse(CodexProtocol.isAllowedStartedItemType("mcpToolCall"))
        XCTAssertFalse(CodexProtocol.isAllowedStartedItemType("fileChange"))

        // Model selection picks default vision model and detects priority tier.
        let modelResult: [String: Any] = [
            "data": [
                ["id": "text-only", "inputModalities": ["text"], "isDefault": true, "hidden": false],
                ["id": "gpt-6.3-astra", "inputModalities": ["text", "image", "audio"], "isDefault": true, "hidden": false, "serviceTiers": ["priority"]],
                ["id": "gpt-6.1-terra", "inputModalities": ["text", "image"], "isDefault": false, "hidden": false, "serviceTiers": [["id": "priority"]]],
            ],
        ]
        let parsed = CodexProtocol.parseModelList(from: modelResult)
        XCTAssertEqual(parsed.count, 3)
        let def = CodexProtocol.selectModel(from: parsed)
        XCTAssertEqual(def?.id, "gpt-6.3-astra")
        XCTAssertEqual(def?.supportsPriority, true)
        let pref = CodexProtocol.selectModel(from: parsed, preferred: "gpt-6.1-terra")
        XCTAssertEqual(pref?.id, "gpt-6.1-terra")
        XCTAssertEqual(pref?.supportsPriority, true)

        // Tool call parsing validates tool name, non-empty steps, drag coords, and max steps.
        let good = CodexProtocol.parseToolCall(params: [
            "tool": "desktop",
            "arguments": ["steps": [
                ["action": "click", "label": "Send", "x": 500, "y": 500],
                ["action": "drag", "x": 100, "y": 100, "to_x": 300, "to_y": 300],
            ]],
        ])
        XCTAssertNil(good.error)
        XCTAssertEqual(good.steps.count, 2)
        XCTAssertEqual(good.steps[0].label, "Send")
        XCTAssertEqual(good.steps[1].toX, 300)
        XCTAssertEqual(good.steps[1].toY, 300)

        let toolResp = CodexProtocol.buildToolResultResponse(id: 7, success: true, text: "Clicked", imageDataURL: "data:image/jpeg;base64,AA==")
        let respResult = try XCTUnwrap(toolResp["result"] as? [String: Any])
        XCTAssertEqual(respResult["success"] as? Bool, true)
        let respItems = try XCTUnwrap(respResult["contentItems"] as? [[String: Any]])
        XCTAssertEqual(respItems.count, 2)

        let wrongTool = CodexProtocol.parseToolCall(params: ["tool": "shell", "arguments": [:]])
        XCTAssertNotNil(wrongTool.error)

        let emptySteps = CodexProtocol.parseToolCall(params: ["tool": "desktop", "arguments": ["steps": []]])
        XCTAssertNotNil(emptySteps.error)

        let tooMany = CodexProtocol.parseToolCall(params: [
            "tool": "desktop",
            "arguments": ["steps": Array(repeating: ["action": "wait", "ms": 10], count: CodexProtocol.maxStepsPerCall + 1)],
        ])
        XCTAssertNotNil(tooMany.error)
    }
}
