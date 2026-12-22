import Foundation

/// Configuration for the fast local GUI task runner's OpenAI-compatible LLM endpoint.
public struct RunnerConfig: Equatable, Sendable {
    public static let defaultEndpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!
    public static let defaultModel = "gemini-2.5-flash-lite"

    public var endpointURL: URL
    public var model: String
    public var apiKey: String?
    public var disableReasoning: Bool

    public init(
        endpointURL: URL = RunnerConfig.defaultEndpoint,
        model: String = RunnerConfig.defaultModel,
        apiKey: String? = nil,
        disableReasoning: Bool = true
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.apiKey = apiKey
        self.disableReasoning = disableReasoning
    }
}

/// Structured decision returned by the fast runner model for each observe→decide→act turn.
public struct RunnerDecision: Codable, Equatable, Sendable {
    public var done: Bool
    public var summary: String
    public var needScreenshot: Bool?
    public var steps: [ActionStepDTO]?

    public init(
        done: Bool,
        summary: String,
        needScreenshot: Bool? = nil,
        steps: [ActionStepDTO]? = nil
    ) {
        self.done = done
        self.summary = summary
        self.needScreenshot = needScreenshot
        self.steps = steps
    }

    enum CodingKeys: String, CodingKey {
        case done, summary, steps
        case needScreenshot = "need_screenshot"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.done = (try? c.decodeIfPresent(Bool.self, forKey: .done)) ?? false
        self.summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        self.needScreenshot = try c.decodeIfPresent(Bool.self, forKey: .needScreenshot)
        self.steps = try c.decodeIfPresent([ActionStepDTO].self, forKey: .steps)
    }
}

/// Pure, testable prompt building, payload construction, and response parsing for `desktop_task`.
public enum TaskRunnerCore {
    public static let defaultMaxSteps = 12
    public static let maxAllowedSteps = 25
    public static let defaultTimeoutMS = 90_000
    public static let minTimeoutMS = 5_000
    public static let maxTimeoutMS = 150_000
    public static let maxTreeChars = 6000

    public static func clampMaxSteps(_ requested: Int?) -> Int {
        min(max(requested ?? defaultMaxSteps, 1), maxAllowedSteps)
    }

    public static func clampTimeoutMS(_ requested: Int?) -> Int {
        min(max(requested ?? defaultTimeoutMS, minTimeoutMS), maxTimeoutMS)
    }

    /// Validates an OpenAI-compatible runner endpoint URL. Plain `http://` is allowed
    /// only for loopback hosts (`127.0.0.1`, `localhost`, `::1`) so API keys and
    /// screenshots are never transmitted unencrypted over the network.
    public static func validateEndpointURL(_ raw: String) -> (url: URL, isLoopback: Bool)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              let host = parsed.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
        if scheme == "https" {
            return (parsed, isLoopback)
        }
        if scheme == "http" && isLoopback {
            return (parsed, true)
        }
        return nil
    }

    /// Redacts any Bearer token that an upstream error body might echo back.
    public static func sanitizeErrorPreview(_ data: Data, maxBytes: Int = 300) -> String {
        let raw = String(decoding: data.prefix(maxBytes), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        let pattern = #"(?i)bearer\s+[A-Za-z0-9._\-~+/=]+"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(raw.startIndex..., in: raw)
            return regex.stringByReplacingMatches(in: raw, range: range, withTemplate: "Bearer [REDACTED]")
        }
        return raw
    }

    /// Checks whether a candidate app query matches the locked target app name/bundle.
    public static func appMatchesTarget(candidate: String, target: String, targetBundleID: String? = nil) -> Bool {
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !c.isEmpty, !t.isEmpty else { return false }
        if c == t || c.contains(t) || t.contains(c) { return true }
        if let bid = targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if c == bid { return true }
        }
        return false
    }

    /// Returns true if the model family supports `reasoning_effort: "none"` for minimum latency.
    public static func supportsReasoningNone(model: String) -> Bool {
        let clean = model
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        return clean.hasPrefix("gemini-2.5") || clean.hasPrefix("gemini-3") || clean.hasPrefix("gpt-5")
    }

    public static let systemPrompt: String = """
        You are a fast macOS GUI automation executor. Accomplish the user's goal in as few iterations as possible.
        Reply with ONLY a single JSON object (no markdown, no extra text):
        {"done":false,"summary":"short note","need_screenshot":false,"steps":[...]}

        Allowed step objects in "steps":
        - {"action":"activate","app":"AppName"}
        - {"action":"click","ref":"@e1"} or {"action":"click","x":120,"y":44} (also "double_click","right_click")
        - {"action":"type","text":"hello"} (types into focused field; "\\n" presses Return)
        - {"action":"set_value","ref":"@e1","text":"value"}
        - {"action":"key","key":"return","modifiers":["cmd"]} (keys: return,tab,escape,space,delete,up,down,left,right,a..z,0..9,f1..f12; modifiers: cmd,shift,opt,ctrl)
        - {"action":"scroll","ref":"@e1","dy":-300} (negative dy scrolls down)
        - {"action":"move","x":100,"y":100} or {"action":"drag","x":100,"y":100,"to_x":200,"to_y":200}
        - {"action":"wait","ms":200}

        Rules:
        - Batch consecutive safe actions (e.g., click field + type + press return) into one "steps" array.
        - Prefer @ref targets from the Accessibility tree over raw (x,y) coordinates.
        - If using screenshot pixel coordinates, convert: screen_x = capture_frame.x + img_x*scale_x, screen_y = capture_frame.y + img_y*scale_y.
        - Set "need_screenshot":true (with empty steps) only if you need a screenshot to see unlabeled/canvas UI.
        - Set "done":true as soon as the goal is complete or blocked, with a concise "summary".
        """

    public static func buildUserPrompt(
        goal: String,
        iteration: Int,
        maxSteps: Int,
        frontmostApp: String?,
        windows: [WindowInfoDTO],
        snapshot: SnapshotResponseDTO?,
        screenshotMeta: String?,
        history: [TaskStepLogDTO]
    ) -> String {
        var lines: [String] = []
        lines.append("GOAL: \(goal)")
        lines.append("STEP: \(iteration)/\(maxSteps)")
        if let front = frontmostApp, !front.isEmpty {
            lines.append("FRONTMOST: \(front)")
        }
        let safeWindows = windows.filter { !Guardrails.isSensitiveApp(name: $0.app, bundleID: $0.bundleID) }
        if !safeWindows.isEmpty {
            let winDesc = safeWindows.prefix(8).map { w -> String in
                let title = (w.title?.isEmpty == false) ? "\"\(w.title!)\"" : "(untitled)"
                let star = w.frontmost ? "*" : ""
                return "\(w.app)\(star) \(title) (\(Int(w.frame.x)),\(Int(w.frame.y)) \(Int(w.frame.width))x\(Int(w.frame.height)))"
            }.joined(separator: "; ")
            lines.append("WINDOWS: \(winDesc)")
        }
        if !history.isEmpty {
            lines.append("RECENT HISTORY:")
            for h in history.suffix(4) {
                let acts = h.actions.isEmpty ? "(none)" : h.actions.joined(separator: ", ")
                let note = (h.note?.isEmpty == false) ? " | \(h.note!)" : ""
                lines.append("- iter \(h.iteration): \(acts)\(note)")
            }
        }
        if let meta = screenshotMeta, !meta.isEmpty {
            lines.append("SCREENSHOT: \(meta)")
        }
        if let snap = snapshot {
            var header = "AX SNAPSHOT (\(snap.snapshotID), app=\(snap.app)"
            if let t = snap.windowTitle, !t.isEmpty {
                header += ", window=\"\(t)\""
            }
            if let f = snap.windowFrame {
                header += ", frame=(\(Int(f.x)),\(Int(f.y)) \(Int(f.width))x\(Int(f.height)))"
            }
            header += "):"
            lines.append(header)
            if snap.tree.isEmpty {
                lines.append("(no accessibility elements)")
            } else if snap.tree.count > maxTreeChars {
                lines.append(String(snap.tree.prefix(maxTreeChars)) + "\n…(truncated)")
            } else {
                lines.append(snap.tree)
            }
        } else {
            lines.append("AX SNAPSHOT: (unavailable)")
        }
        return lines.joined(separator: "\n")
    }

    public static func buildChatRequestBody(
        config: RunnerConfig,
        userPrompt: String,
        jpegBase64: String?
    ) throws -> Data {
        var payload: [String: Any] = [
            "model": config.model,
            "temperature": 0,
            "max_tokens": 512,
            "response_format": ["type": "json_object"],
        ]
        if config.disableReasoning && supportsReasoningNone(model: config.model) {
            payload["reasoning_effort"] = "none"
        }

        let userContent: Any
        if let b64 = jpegBase64, !b64.isEmpty {
            userContent = [
                ["type": "text", "text": userPrompt],
                [
                    "type": "image_url",
                    "image_url": ["url": "data:image/jpeg;base64,\(b64)"],
                ],
            ]
        } else {
            userContent = userPrompt
        }

        payload["messages"] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": userContent],
        ]

        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    /// Parses a `RunnerDecision` from raw LLM text (handling plain JSON, markdown code fences,
    /// or surrounding prose containing a JSON object).
    public static func parseDecision(from raw: String) throws -> RunnerDecision {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "TaskRunnerCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "empty model response"])
        }

        var candidate = trimmed
        if candidate.hasPrefix("```") {
            let lines = candidate.components(separatedBy: .newlines)
            if lines.count >= 2 {
                let inner = lines.dropFirst().dropLast(lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true ? 1 : 0)
                candidate = inner.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if let extracted = extractFirstJSONObject(from: candidate) {
            candidate = extracted
        }

        guard let data = candidate.data(using: .utf8) else {
            throw NSError(domain: "TaskRunnerCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "invalid UTF-8 model response"])
        }
        return try JSONDecoder().decode(RunnerDecision.self, from: data)
    }

    /// Extracts text content from an OpenAI `/chat/completions` JSON response body.
    public static func extractChatContent(from responseData: Data) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw NSError(domain: "TaskRunnerCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "unexpected chat completions response structure"])
        }
        if let str = message["content"] as? String {
            return str
        }
        if let parts = message["content"] as? [[String: Any]] {
            let texts = parts.compactMap { $0["text"] as? String }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        throw NSError(domain: "TaskRunnerCore", code: 4, userInfo: [NSLocalizedDescriptionKey: "chat completion message contained no text content"])
    }

    private static func extractFirstJSONObject(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escape = false
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escape {
                    escape = false
                } else if ch == "\\" {
                    escape = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...idx])
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }
}
