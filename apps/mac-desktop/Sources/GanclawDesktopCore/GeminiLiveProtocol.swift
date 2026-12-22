import Foundation

/// A single desktop step emitted by Gemini Live's `desktop` function call.
/// Coordinates `x`, `y`, `toX`, `toY` are normalized 0...1000 within the latest sent frame.
public struct LiveActionStep: Codable, Equatable, Sendable {
    public var action: String
    public var app: String?
    public var label: String?
    public var x: Double?
    public var y: Double?
    public var toX: Double?
    public var toY: Double?
    public var text: String?
    public var key: String?
    public var modifiers: [String]?
    public var dx: Double?
    public var dy: Double?
    public var ms: Int?

    public init(
        action: String,
        app: String? = nil,
        label: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        text: String? = nil,
        key: String? = nil,
        modifiers: [String]? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        ms: Int? = nil
    ) {
        self.action = action
        self.app = app
        self.label = label
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.text = text
        self.key = key
        self.modifiers = modifiers
        self.dx = dx
        self.dy = dy
        self.ms = ms
    }

    enum CodingKeys: String, CodingKey {
        case action, app, label, x, y, text, key, modifiers, dx, dy, ms
        case toX = "to_x"
        case toY = "to_y"
    }
}

public struct LiveDesktopToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    public var steps: [LiveActionStep]
    public var decodeError: String?

    public init(id: String, name: String, steps: [LiveActionStep], decodeError: String? = nil) {
        self.id = id
        self.name = name
        self.steps = steps
        self.decodeError = decodeError
    }
}

public struct GeminiLiveEvent: Equatable, Sendable {
    public var ready: Bool = false
    public var resumptionHandle: String?
    public var goAway: Bool = false
    public var inputTranscript: String?
    public var outputTranscript: String?
    public var interrupted: Bool = false
    public var turnComplete: Bool = false
    public var audioChunks24k: [Data] = []
    public var toolCalls: [LiveDesktopToolCall] = []
    public var cancelledToolIDs: [String] = []
    public var errorMessage: String?

    public init() {}
}

/// Pure, testable Gemini Live (`BidiGenerateContent`) WebSocket wire codec.
public enum GeminiLiveProtocol {
    public static let defaultModel = "gemini-4-live"
    public static let websocketURL = URL(
        string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )!

    public static let systemInstruction: String = """
        You are Ganclaw Desktop, a fast voice-and-vision macOS assistant seeing a live view of the user's active screen.
        Wait for a spoken or typed request before acting. Never act on a screen change alone.
        When the user asks you to perform a desktop action, call the `desktop` tool immediately without narrating first.
        Wait for the tool response and fresh screen image before issuing any follow-up batch.
        Batch consecutive safe steps (e.g. click + type + press return) into one `steps` array.
        For clicking labeled buttons/tabs/links, prefer setting `"label"` (matched via fast on-device OCR) and also include normalized `"x"` and `"y"` (0 to 1000 across the visible image) as fallback.
        For unlabeled icons or areas, pass normalized `"x"` and `"y"` (0 to 1000).
        Do not repeat a scroll, click, or keypress while the UI is still updating.
        After completing the request, reply aloud in one short, natural sentence.
        """

    /// Converts normalized 0...1000 coordinates into global macOS logical screen points
    /// relative to the frame of the image that was sent to the model.
    /// Rejects out-of-range coordinates instead of clamping to window corners.
    public static func normalizedToScreenPoint(
        xNorm: Double,
        yNorm: Double,
        captureFrame: RectDTO
    ) -> PointDTO? {
        guard xNorm.isFinite, yNorm.isFinite,
              xNorm >= 0.0, xNorm <= 1000.0,
              yNorm >= 0.0, yNorm <= 1000.0,
              captureFrame.width > 0, captureFrame.height > 0 else {
            return nil
        }
        return PointDTO(
            x: captureFrame.x + (xNorm / 1000.0) * captureFrame.width,
            y: captureFrame.y + (yNorm / 1000.0) * captureFrame.height
        )
    }

    public static func buildSetupMessage(model: String = defaultModel, resumptionHandle: String? = nil) throws -> Data {
        let normalizedModel = model.hasPrefix("models/") ? model : "models/\(model)"
        let stepSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "action": [
                    "type": "string",
                    "enum": ["open", "click", "double_click", "right_click", "type", "key", "scroll", "drag", "wait"],
                ],
                "app": ["type": "string", "description": "App name for open (e.g. Google Chrome, Notes, Spotify)"],
                "label": ["type": "string", "description": "Visible text label on screen for click/double_click/right_click (matched via fast local OCR)"],
                "x": ["type": "number", "description": "Normalized X coordinate (0-1000 across the visible image)"],
                "y": ["type": "number", "description": "Normalized Y coordinate (0-1000 across the visible image)"],
                "to_x": ["type": "number", "description": "Normalized destination X (0-1000) for drag"],
                "to_y": ["type": "number", "description": "Normalized destination Y (0-1000) for drag"],
                "text": ["type": "string", "description": "Text to type (use \\n for Return)"],
                "key": ["type": "string", "description": "Key name (return, tab, escape, space, delete, up, down, left, right, a..z, 0..9)"],
                "modifiers": [
                    "type": "array",
                    "items": ["type": "string", "enum": ["cmd", "shift", "opt", "ctrl"]],
                ],
                "dx": ["type": "number", "description": "Horizontal scroll delta in pixels"],
                "dy": ["type": "number", "description": "Vertical scroll delta in pixels (negative scrolls down)"],
                "ms": ["type": "integer", "description": "Wait milliseconds (0-3000)"],
            ],
            "required": ["action"],
        ]

        let toolDecl: [String: Any] = [
            "name": "desktop",
            "description": "Execute one or more macOS desktop actions (open app, click by label or 0-1000 coords, type, key shortcut, scroll, drag, wait).",
            "parametersJsonSchema": [
                "type": "object",
                "properties": [
                    "steps": [
                        "type": "array",
                        "items": stepSchema,
                        "minItems": 1,
                    ],
                ],
                "required": ["steps"],
            ],
        ]

        let setup: [String: Any] = [
            "model": normalizedModel,
            "generationConfig": [
                "responseModalities": ["AUDIO"],
            ],
            "systemInstruction": [
                "parts": [["text": systemInstruction]],
            ],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "silenceDurationMs": 260,
                ],
            ],
            "contextWindowCompression": [
                "slidingWindow": [String: Any](),
            ],
            "sessionResumption": resumptionHandle.map { ["handle": $0] } ?? [String: Any](),
            "tools": [
                ["functionDeclarations": [toolDecl]],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: ["setup": setup], options: [])
    }

    public static func buildAudioChunkMessage(pcm16kBase64: String) throws -> Data {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16kBase64,
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    public static func buildVideoFrameMessage(jpegBase64: String) throws -> Data {
        let payload: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpegBase64,
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    public static func buildTypedTurnMessage(text: String, jpegBase64: String?) throws -> Data {
        var parts: [[String: Any]] = []
        if let b64 = jpegBase64, !b64.isEmpty {
            parts.append(["inlineData": ["mimeType": "image/jpeg", "data": b64]])
        }
        parts.append(["text": text])
        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    ["role": "user", "parts": parts],
                ],
                "turnComplete": true,
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    public static func buildToolResponseMessage(
        callID: String,
        name: String,
        ok: Bool,
        detail: String,
        jpegBase64: String?
    ) throws -> Data {
        var respEntry: [String: Any] = [
            "id": callID,
            "name": name,
            "response": [
                "ok": ok,
                "result": detail,
            ],
        ]
        if let b64 = jpegBase64, !b64.isEmpty {
            respEntry["parts"] = [
                ["inlineData": ["mimeType": "image/jpeg", "data": b64]],
            ]
        }
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": [respEntry],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    public static func parseServerEvent(from data: Data) throws -> GeminiLiveEvent {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "GeminiLiveProtocol", code: 1, userInfo: [NSLocalizedDescriptionKey: "non-object WebSocket frame"])
        }
        var ev = GeminiLiveEvent()
        if root["setupComplete"] != nil {
            ev.ready = true
        }
        if let res = root["sessionResumptionUpdate"] as? [String: Any],
           let handle = res["newHandle"] as? String, !handle.isEmpty {
            ev.resumptionHandle = handle
        }
        if root["goAway"] != nil {
            ev.goAway = true
        }
        if let errObj = root["error"] as? [String: Any] {
            ev.errorMessage = (errObj["message"] as? String) ?? "Gemini Live server error"
        }
        if let cancel = root["toolCallCancellation"] as? [String: Any],
           let ids = cancel["ids"] as? [String] {
            ev.cancelledToolIDs = ids
        }

        if let sc = root["serverContent"] as? [String: Any] {
            if let it = sc["inputTranscription"] as? [String: Any],
               let txt = it["text"] as? String, !txt.isEmpty {
                ev.inputTranscript = txt
            }
            if let ot = sc["outputTranscription"] as? [String: Any],
               let txt = ot["text"] as? String, !txt.isEmpty {
                ev.outputTranscript = txt
            }
            if sc["interrupted"] as? Bool == true {
                ev.interrupted = true
            }
            if sc["turnComplete"] as? Bool == true {
                ev.turnComplete = true
            }
            if let mt = sc["modelTurn"] as? [String: Any],
               let parts = mt["parts"] as? [[String: Any]] {
                for p in parts {
                    if let inline = p["inlineData"] as? [String: Any],
                       let mime = inline["mimeType"] as? String,
                       mime.lowercased().hasPrefix("audio/pcm"),
                       let b64 = inline["data"] as? String,
                       let pcm = Data(base64Encoded: b64) {
                        ev.audioChunks24k.append(pcm)
                    }
                }
            }
        }

        if let tc = root["toolCall"] as? [String: Any],
           let calls = tc["functionCalls"] as? [[String: Any]] {
            let decoder = JSONDecoder()
            for c in calls {
                guard let id = c["id"] as? String,
                      let name = c["name"] as? String else { continue }
                guard name == "desktop" else {
                    ev.toolCalls.append(LiveDesktopToolCall(
                        id: id,
                        name: name,
                        steps: [],
                        decodeError: "unknown tool '\(name)'"
                    ))
                    continue
                }
                guard let args = c["args"] as? [String: Any],
                      let rawSteps = args["steps"] else {
                    ev.toolCalls.append(LiveDesktopToolCall(
                        id: id,
                        name: name,
                        steps: [],
                        decodeError: "missing steps array in desktop tool call"
                    ))
                    continue
                }
                do {
                    let stepData = try JSONSerialization.data(withJSONObject: rawSteps)
                    let decoded = try decoder.decode([LiveActionStep].self, from: stepData)
                    if decoded.isEmpty {
                        ev.toolCalls.append(LiveDesktopToolCall(
                            id: id,
                            name: name,
                            steps: [],
                            decodeError: "steps array must not be empty"
                        ))
                    } else {
                        ev.toolCalls.append(LiveDesktopToolCall(id: id, name: name, steps: decoded))
                    }
                } catch {
                    ev.toolCalls.append(LiveDesktopToolCall(
                        id: id,
                        name: name,
                        steps: [],
                        decodeError: "invalid desktop steps JSON: \(error.localizedDescription)"
                    ))
                }
            }
        }

        return ev
    }

    /// Fast 64-bit FNV-1a hash for detecting unchanged screen frames without heavy hashing.
    public static func frameDigest(_ data: Data, frame: RectDTO) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        func mix(_ v: UInt64) {
            h ^= v
            h &*= 1099511628211
        }
        mix(frame.x.bitPattern)
        mix(frame.y.bitPattern)
        mix(frame.width.bitPattern)
        mix(frame.height.bitPattern)
        // Sample every 16th byte plus length for ~0.05ms change detection on 60KB JPEGs.
        mix(UInt64(data.count))
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            while i < raw.count {
                h ^= UInt64(ptr[i])
                h &*= 1099511628211
                i += 16
            }
        }
        return h
    }
}
