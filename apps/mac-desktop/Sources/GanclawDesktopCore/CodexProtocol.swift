import Foundation

/// Locates a local `codex` CLI binary on macOS (standalone, Homebrew, or bundled in ChatGPT.app/Codex.app).
public enum CodexBinaryLocator {
    public static func candidatePaths(
        explicitPath: String? = nil,
        homeDir: String = NSHomeDirectory(),
        envPath: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> [String] {
        if let exp = explicitPath?.trimmingCharacters(in: .whitespacesAndNewlines), !exp.isEmpty {
            // When the caller explicitly names a binary, do not silently fall back to another one.
            return [exp]
        }
        var out: [String] = []
        let standardDirs = [
            "\(homeDir)/.local/bin",
            "\(homeDir)/.codex/packages/standalone/current/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        for dir in standardDirs {
            out.append("\(dir)/codex")
        }
        out.append("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        out.append("/Applications/Codex.app/Contents/Resources/codex")

        for dir in envPath.split(separator: ":").map(String.init) where dir.hasPrefix("/") {
            let candidate = "\(dir)/codex"
            if !out.contains(candidate) {
                out.append(candidate)
            }
        }
        return out
    }

    public static func locate(
        explicitPath: String? = nil,
        homeDir: String = NSHomeDirectory(),
        envPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        for path in candidatePaths(explicitPath: explicitPath, homeDir: homeDir, envPath: envPath) {
            if isExecutable(path) {
                return path
            }
        }
        return nil
    }
}

public struct CodexModelInfo: Equatable, Sendable {
    public var id: String
    public var supportsImage: Bool
    public var isDefault: Bool
    public var hidden: Bool
    public var supportsPriority: Bool

    public init(id: String, supportsImage: Bool, isDefault: Bool, hidden: Bool, supportsPriority: Bool) {
        self.id = id
        self.supportsImage = supportsImage
        self.isDefault = isDefault
        self.hidden = hidden
        self.supportsPriority = supportsPriority
    }
}

/// Pure, testable JSON-RPC protocol helpers for driving `codex app-server --stdio`
/// using the user's ChatGPT subscription (zero API key required).
public enum CodexProtocol {
    public static let maxStepsPerCall = 16
    public static let maxRoundsPerTurn = 15

    public static let baseInstructions: String = """
        You are Ganclaw Desktop, a fast macOS GUI automation executor.
        Accomplish the user's request in as few tool calls as possible using ONLY the `desktop` function.
        Do not use shell commands, filesystem access, web search, or other tools.
        For clicking labeled buttons/tabs/links, prefer setting "label" (matched via exact local OCR) and also include normalized "x" and "y" (0 to 1000 across the visible image) as fallback.
        For unlabeled areas or icons, pass normalized "x" and "y" (0 to 1000).
        Batch consecutive safe actions (e.g. click field + type + press return) into one "steps" array.
        Wait for the tool result and fresh screenshot before deciding whether another step is needed.
        When done (or if blocked), reply concisely in one short sentence without calling any more tools.
        """

    private static let allowedChildEnvKeys: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
        "CODEX_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "TERM", "SHELL",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
    ]

    /// Allowlists only safe system/session/proxy environment variables for the child
    /// `codex app-server` so API keys, base URL overrides, and cloud secrets are never inherited.
    public static func sanitizedChildEnvironment(from env: [String: String]) -> [String: String] {
        var clean: [String: String] = [:]
        for (k, v) in env where allowedChildEnvKeys.contains(k) {
            clean[k] = v
        }
        return clean
    }

    private static let allowedStartedItemTypes: Set<String> = [
        "agentMessage", "reasoning", "dynamicToolCall", "userMessage", "plan", "contextCompaction",
    ]

    /// Fail-closed check for Codex `item/started` notifications: only allow messages,
    /// reasoning, and our `desktop` dynamic tool call (rejecting shell/file/MCP/web items).
    public static func isAllowedStartedItemType(_ itemType: String) -> Bool {
        allowedStartedItemTypes.contains(itemType)
    }

    public static func parseModelList(from result: [String: Any]) -> [CodexModelInfo] {
        guard let data = result["data"] as? [[String: Any]] else { return [] }
        var out: [CodexModelInfo] = []
        for entry in data {
            guard let id = entry["id"] as? String, !id.isEmpty else { continue }
            let mods = (entry["inputModalities"] as? [String]) ?? []
            let supportsImage = mods.contains { $0.lowercased() == "image" }
            let isDefault = (entry["isDefault"] as? Bool) ?? false
            let hidden = (entry["hidden"] as? Bool) ?? false
            var supportsPriority = false
            if let tiers = entry["serviceTiers"] as? [Any] {
                for t in tiers {
                    if let s = t as? String, s.lowercased() == "priority" {
                        supportsPriority = true
                    } else if let d = t as? [String: Any], (d["id"] as? String)?.lowercased() == "priority" {
                        supportsPriority = true
                    }
                }
            }
            out.append(CodexModelInfo(
                id: id,
                supportsImage: supportsImage,
                isDefault: isDefault,
                hidden: hidden,
                supportsPriority: supportsPriority
            ))
        }
        return out
    }

    public static func selectModel(from models: [CodexModelInfo], preferred: String? = nil) -> CodexModelInfo? {
        let vision = models.filter(\.supportsImage)
        guard !vision.isEmpty else { return nil }
        if let pref = preferred?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            let lower = pref.lowercased()
            if let match = vision.first(where: { $0.id.lowercased() == lower }) {
                return match
            }
        }
        if let def = vision.first(where: { !$0.hidden && $0.isDefault }) {
            return def
        }
        if let vis = vision.first(where: { !$0.hidden }) {
            return vis
        }
        return vision.first
    }

    public static func desktopToolInputSchema() -> [String: Any] {
        let stepSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "action": [
                    "type": "string",
                    "enum": ["open", "click", "double_click", "right_click", "type", "key", "scroll", "drag", "wait"],
                ],
                "app": ["type": "string", "description": "Exact app name for open (e.g. Google Chrome, Notes, Spotify)"],
                "label": ["type": "string", "description": "Exact visible text label on screen for click/double_click/right_click"],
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
        return [
            "type": "object",
            "properties": [
                "steps": [
                    "type": "array",
                    "items": stepSchema,
                    "minItems": 1,
                    "maxItems": maxStepsPerCall,
                ],
            ],
            "required": ["steps"],
        ]
    }

    public static func buildInitializeRequest(id: Int) -> [String: Any] {
        [
            "id": id,
            "method": "initialize",
            "params": [
                "clientInfo": [
                    "name": "ganclaw-desktop",
                    "title": "Ganclaw Desktop",
                    "version": "1.0",
                ],
                "capabilities": [
                    "experimentalApi": true,
                ],
            ],
        ]
    }

    public static func buildThreadStartRequest(id: Int, model: String, cwd: String) -> [String: Any] {
        [
            "id": id,
            "method": "thread/start",
            "params": [
                "model": model,
                "modelProvider": "openai",
                "ephemeral": true,
                "cwd": cwd,
                "sandbox": "read-only",
                "approvalPolicy": "never",
                "environments": [Any](),
                "baseInstructions": baseInstructions,
                "dynamicTools": [
                    [
                        "type": "function",
                        "name": "desktop",
                        "description": "Execute one or more macOS desktop actions (open app, click by exact label or 0-1000 coords, type, key shortcut, scroll, drag, wait).",
                        "inputSchema": desktopToolInputSchema(),
                    ],
                ],
            ],
        ]
    }

    public static func buildTurnStartRequest(
        id: Int,
        threadID: String,
        text: String,
        imageDataURL: String?,
        effort: String = "low",
        usePriorityTier: Bool = false
    ) -> [String: Any] {
        var input: [[String: Any]] = []
        if let img = imageDataURL, !img.isEmpty {
            input.append(["type": "image", "url": img])
        }
        input.append(["type": "text", "text": text, "text_elements": [Any]()])

        var params: [String: Any] = [
            "threadId": threadID,
            "input": input,
            "effort": effort,
        ]
        if usePriorityTier {
            params["serviceTierForTurn"] = "priority"
        }
        return [
            "id": id,
            "method": "turn/start",
            "params": params,
        ]
    }

    public static func parseToolCall(params: [String: Any]) -> (steps: [LiveActionStep], error: String?) {
        guard let tool = params["tool"] as? String else {
            return ([], "missing tool name")
        }
        guard tool == "desktop" else {
            return ([], "unsupported tool '\(tool)'; only desktop is allowed")
        }
        guard let args = params["arguments"] as? [String: Any],
              let rawSteps = args["steps"] else {
            return ([], "missing steps array in desktop arguments")
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: rawSteps)
            let steps = try JSONDecoder().decode([LiveActionStep].self, from: data)
            if steps.isEmpty {
                return ([], "steps array must not be empty")
            }
            if steps.count > maxStepsPerCall {
                return ([], "too many steps (\(steps.count)); send at most \(maxStepsPerCall) per call")
            }
            return (steps, nil)
        } catch {
            return ([], "invalid steps JSON: \(error.localizedDescription)")
        }
    }

    public static func buildToolResultResponse(
        id: Any,
        success: Bool,
        text: String,
        imageDataURL: String?
    ) -> [String: Any] {
        var items: [[String: Any]] = [
            ["type": "inputText", "text": text],
        ]
        if let img = imageDataURL, !img.isEmpty {
            items.append(["type": "inputImage", "imageUrl": img])
        }
        return [
            "id": id,
            "result": [
                "success": success,
                "contentItems": items,
            ],
        ]
    }

    public static func buildUnsupportedMethodError(id: Any) -> [String: Any] {
        [
            "id": id,
            "error": [
                "code": -32601,
                "message": "Unsupported request",
            ],
        ]
    }
}
