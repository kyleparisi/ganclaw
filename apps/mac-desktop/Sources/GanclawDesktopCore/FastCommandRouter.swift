import Foundation

/// A Tier 0 local desktop command resolved without any LLM call (~10–110 ms).
public enum LocalCommand: Equatable, Sendable {
    /// Execute one or more `DesktopController.act` steps directly.
    case steps([ActionStepDTO], summary: String)
    /// Open or activate a macOS app by name (launching it if not yet running).
    case openApp(name: String, summary: String)
    /// Locate a visible text label via Apple Vision ANE OCR and click it.
    case clickText(query: String, clickAction: String, summary: String)
}

/// Direction remembered so follow-ups like "a little more" repeat the last scroll.
public enum ScrollDirection: Equatable, Sendable {
    case down, up, left, right
}

/// Deterministic zero-LLM command parser for common voice and typed desktop actions.
public enum FastCommandRouter {
    private static let appAliases: [String: String] = [
        "chrome": "Google Chrome",
        "google chrome": "Google Chrome",
        "browser": "Google Chrome",
        "safari": "Safari",
        "notes": "Notes",
        "mail": "Mail",
        "email": "Mail",
        "messages": "Messages",
        "imessage": "Messages",
        "finder": "Finder",
        "files": "Finder",
        "terminal": "Terminal",
        "settings": "System Settings",
        "system settings": "System Settings",
        "system preferences": "System Settings",
        "spotify": "Spotify",
        "music": "Music",
        "apple music": "Music",
        "calendar": "Calendar",
        "slack": "Slack",
        "xcode": "Xcode",
        "vscode": "Visual Studio Code",
        "vs code": "Visual Studio Code",
        "visual studio code": "Visual Studio Code",
        "textedit": "TextEdit",
        "calculator": "Calculator",
        "preview": "Preview",
        "claude": "Claude",
        "chatgpt": "ChatGPT",
    ]

    private static let keyAliases: [String: String] = [
        "enter": "return",
        "cr": "return",
        "esc": "escape",
        "del": "delete",
        "backspace": "delete",
        "spacebar": "space",
        "space bar": "space",
        "arrow up": "up",
        "arrow down": "down",
        "arrow left": "left",
        "arrow right": "right",
        "pgup": "pageup",
        "page up": "pageup",
        "pgdn": "pagedown",
        "page down": "pagedown",
    ]

    private static let modifierAliases: [String: String] = [
        "cmd": "cmd",
        "command": "cmd",
        "primary": "cmd",
        "super": "cmd",
        "meta": "cmd",
        "shift": "shift",
        "opt": "opt",
        "option": "opt",
        "alt": "opt",
        "ctrl": "ctrl",
        "control": "ctrl",
        "ctl": "ctrl",
        "fn": "fn",
    ]

    /// Attempts to parse a natural voice or typed instruction into a zero-LLM local command.
    /// Returns `nil` for open-ended or multi-step requests that require an LLM.
    public static func parse(
        _ rawInput: String,
        lastScroll: ScrollDirection? = nil
    ) -> (command: LocalCommand, scrollDirection: ScrollDirection?)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Preserve case for "type ..." before lowercasing.
        let strippedRaw = stripConversationalPrefix(trimmed)
        let lower = normalizeForMatching(strippedRaw)
        guard !lower.isEmpty else { return nil }

        // 1. Explicit typing: "type hello world"
        if let typed = extractAfterPrefix(strippedRaw, prefixes: ["type "]) {
            let text = typed.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty {
                return (.steps([ActionStepDTO(action: "type", text: text)], summary: "Typed \"\(text.prefix(40))\""), nil)
            }
        }

        // 2. Scroll commands (0 screenshots, 0 LLM calls)
        if let scroll = parseScroll(lower, lastScroll: lastScroll) {
            return scroll
        }

        // 3. Common natural shortcuts
        if let shortcut = parseNaturalShortcut(lower) {
            return (shortcut, nil)
        }

        // 4. Explicit key / chord: "press cmd+l", "hit enter", "cmd+t"
        if let keyCmd = parseKeyCommand(lower) {
            return (keyCmd, nil)
        }

        // 5. Open / switch to app: "open Chrome", "switch to Spotify", "focus Notes"
        if let openCmd = parseOpenApp(strippedRaw, lower: lower) {
            return (openCmd, nil)
        }

        // 6. Click visible text label via Apple Vision ANE OCR: "click Reply", "double click Inbox", "right click Save"
        if let clickCmd = parseClickText(strippedRaw, lower: lower) {
            return (clickCmd, nil)
        }

        return nil
    }

    private static func stripConversationalPrefix(_ s: String) -> String {
        var cur = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"^(?i)(?:hey,?\s+)?ganclaw,?\s+"#,
            #"^(?i)(?:please,?\s+)?(?:can|could|would)\s+you\s+"#,
            #"^(?i)please,?\s+"#,
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat) {
                let range = NSRange(cur.startIndex..., in: cur)
                let replaced = regex.stringByReplacingMatches(in: cur, range: range, withTemplate: "")
                if replaced != cur {
                    cur = replaced.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return cur
    }

    private static func normalizeForMatching(_ s: String) -> String {
        var cur = s.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?。 ").union(.whitespacesAndNewlines))
        if cur.hasSuffix(" please") {
            cur = String(cur.dropLast(" please".count)).trimmingCharacters(in: CharacterSet(charactersIn: ", "))
        }
        return cur.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func extractAfterPrefix(_ raw: String, prefixes: [String]) -> String? {
        let lower = raw.lowercased()
        for p in prefixes {
            if lower.hasPrefix(p) {
                return String(raw.dropFirst(p.count))
            }
        }
        return nil
    }

    private static func parseScroll(
        _ lower: String,
        lastScroll: ScrollDirection?
    ) -> (command: LocalCommand, scrollDirection: ScrollDirection?)? {
        // Repeat last scroll direction ("a little more", "more", "again", "keep scrolling")
        if let prev = lastScroll,
           ["a little more", "little more", "more", "keep scrolling", "scroll more", "again"].contains(lower) {
            return makeScroll(dir: prev, magnitude: 320, label: "Scrolled \(dirName(prev)) a little more")
        }

        let isSmall = lower.contains("a little") || lower.contains("slightly") || lower.contains("bit")
        let isBig = lower.contains("a lot") || lower.contains("way ") || lower.contains("fast") || lower.contains("page")
        let mag: Double = isSmall ? 240 : (isBig ? 850 : 480)

        if lower == "scroll down" || lower == "scroll down a little" || lower == "scroll down a bit"
            || lower == "scroll down slightly" || lower == "scroll down a lot" || lower == "scroll down fast"
            || lower == "page down" || lower == "scroll page down" {
            return makeScroll(dir: .down, magnitude: mag, label: "Scrolled down")
        }
        if lower == "scroll up" || lower == "scroll up a little" || lower == "scroll up a bit"
            || lower == "scroll up slightly" || lower == "scroll up a lot" || lower == "scroll up fast"
            || lower == "page up" || lower == "scroll page up" {
            return makeScroll(dir: .up, magnitude: mag, label: "Scrolled up")
        }
        if lower == "scroll left" || lower == "scroll left a little" || lower == "scroll left a lot" {
            return makeScroll(dir: .left, magnitude: mag, label: "Scrolled left")
        }
        if lower == "scroll right" || lower == "scroll right a little" || lower == "scroll right a lot" {
            return makeScroll(dir: .right, magnitude: mag, label: "Scrolled right")
        }
        if lower == "scroll to top" || lower == "scroll to the top" || lower == "go to top" {
            return (.steps([ActionStepDTO(action: "key", key: "up", modifiers: ["cmd"])], summary: "Scrolled to top"), .up)
        }
        if lower == "scroll to bottom" || lower == "scroll to the bottom" || lower == "go to bottom" {
            return (.steps([ActionStepDTO(action: "key", key: "down", modifiers: ["cmd"])], summary: "Scrolled to bottom"), .down)
        }
        return nil
    }

    private static func makeScroll(
        dir: ScrollDirection,
        magnitude: Double,
        label: String
    ) -> (command: LocalCommand, scrollDirection: ScrollDirection?) {
        let step: ActionStepDTO
        switch dir {
        case .down: step = ActionStepDTO(action: "scroll", dx: 0, dy: -magnitude)
        case .up: step = ActionStepDTO(action: "scroll", dx: 0, dy: magnitude)
        case .left: step = ActionStepDTO(action: "scroll", dx: magnitude, dy: 0)
        case .right: step = ActionStepDTO(action: "scroll", dx: -magnitude, dy: 0)
        }
        return (.steps([step], summary: label), dir)
    }

    private static func dirName(_ dir: ScrollDirection) -> String {
        switch dir {
        case .down: return "down"
        case .up: return "up"
        case .left: return "left"
        case .right: return "right"
        }
    }

    private static func parseNaturalShortcut(_ lower: String) -> LocalCommand? {
        let map: [String: (key: String, mods: [String], label: String)] = [
            "go back": ("[", ["cmd"], "Went back (⌘[)"),
            "navigate back": ("[", ["cmd"], "Went back (⌘[)"),
            "back": ("[", ["cmd"], "Went back (⌘[)"),
            "go forward": ("]", ["cmd"], "Went forward (⌘])"),
            "forward": ("]", ["cmd"], "Went forward (⌘])"),
            "new tab": ("t", ["cmd"], "Opened new tab (⌘T)"),
            "open new tab": ("t", ["cmd"], "Opened new tab (⌘T)"),
            "close tab": ("w", ["cmd"], "Closed tab (⌘W)"),
            "close window": ("w", ["cmd"], "Closed window (⌘W)"),
            "reopen tab": ("t", ["cmd", "shift"], "Reopened tab (⇧⌘T)"),
            "refresh": ("r", ["cmd"], "Refreshed (⌘R)"),
            "reload": ("r", ["cmd"], "Reloaded (⌘R)"),
            "reload page": ("r", ["cmd"], "Reloaded (⌘R)"),
            "copy": ("c", ["cmd"], "Copied (⌘C)"),
            "paste": ("v", ["cmd"], "Pasted (⌘V)"),
            "cut": ("x", ["cmd"], "Cut (⌘X)"),
            "undo": ("z", ["cmd"], "Undid (⌘Z)"),
            "redo": ("z", ["cmd", "shift"], "Redid (⇧⌘Z)"),
            "select all": ("a", ["cmd"], "Selected all (⌘A)"),
            "save": ("s", ["cmd"], "Saved (⌘S)"),
            "find": ("f", ["cmd"], "Opened find (⌘F)"),
            "address bar": ("l", ["cmd"], "Focused address bar (⌘L)"),
            "focus address bar": ("l", ["cmd"], "Focused address bar (⌘L)"),
            "new window": ("n", ["cmd"], "Opened new window (⌘N)"),
            "hide window": ("h", ["cmd"], "Hid app (⌘H)"),
            "minimize": ("m", ["cmd"], "Minimized window (⌘M)"),
            "minimize window": ("m", ["cmd"], "Minimized window (⌘M)"),
            "zoom in": ("=", ["cmd"], "Zoomed in (⌘+)"),
            "zoom out": ("-", ["cmd"], "Zoomed out (⌘-)"),
        ]
        if let entry = map[lower] {
            return .steps(
                [ActionStepDTO(action: "key", key: entry.key, modifiers: entry.mods.isEmpty ? nil : entry.mods)],
                summary: entry.label
            )
        }
        return nil
    }

    private static func parseKeyCommand(_ lower: String) -> LocalCommand? {
        var rawChord = lower
        var hadVerb = false
        for prefix in ["press ", "hit ", "key ", "send "] {
            if rawChord.hasPrefix(prefix) {
                rawChord = String(rawChord.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                hadVerb = true
                break
            }
        }
        // Without an explicit verb, require a "+" chord or a well-known navigation key so
        // normal words don't accidentally fire keystrokes.
        let bareNavKeys: Set<String> = ["enter", "return", "escape", "esc", "tab", "delete", "backspace"]
        if !hadVerb && !rawChord.contains("+") && !bareNavKeys.contains(rawChord) {
            return nil
        }
        // Normalize spoken "command l" or "cmd + l"
        let tokens: [String]
        if rawChord.contains("+") {
            tokens = rawChord.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        } else {
            tokens = rawChord.split(separator: " ").map(String.init)
        }
        guard !tokens.isEmpty, tokens.count <= 5 else { return nil }

        var mods: [String] = []
        for modTok in tokens.dropLast() {
            guard let m = modifierAliases[modTok] else { return nil }
            if !mods.contains(m) { mods.append(m) }
        }
        let rawKey = tokens.last!
        let mappedKey = keyAliases[rawKey] ?? rawKey
        guard KeyCodes.keyCode(for: mappedKey) != nil else { return nil }

        let desc = mods.isEmpty ? mappedKey : (mods.joined(separator: "+") + "+" + mappedKey)
        return .steps(
            [ActionStepDTO(action: "key", key: mappedKey, modifiers: mods.isEmpty ? nil : mods)],
            summary: "Pressed \(desc)"
        )
    }

    private static func parseOpenApp(_ strippedRaw: String, lower: String) -> LocalCommand? {
        let prefixes = ["open ", "switch to ", "focus ", "go to ", "launch ", "show "]
        for p in prefixes {
            if lower.hasPrefix(p) {
                var candidate = String(strippedRaw.dropFirst(p.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".!?\"' "))
                var candLower = candidate.lowercased()
                // Reject multi-step clauses like "open Chrome and search for cats"
                if candLower.contains(" and ") || candLower.contains(" then ") || candLower.contains(" to ") {
                    return nil
                }
                if candLower.hasPrefix("the ") {
                    candidate = String(candidate.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    candLower = candidate.lowercased()
                }
                for suffix in [" application", " app"] {
                    if candLower.hasSuffix(suffix) && candidate.count > suffix.count {
                        candidate = String(candidate.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                        candLower = candidate.lowercased()
                    }
                }
                guard !candidate.isEmpty, candidate.count <= 48 else { return nil }
                // Only fast-route "go to" / "show" for known app aliases so "go to settings page"
                // inside a web app isn't misinterpreted as opening System Settings unless exact.
                if (p == "go to " || p == "show ") && appAliases[candLower] == nil {
                    return nil
                }
                let resolved = appAliases[candLower] ?? candidate
                return .openApp(name: resolved, summary: "Opened \(resolved)")
            }
        }
        return nil
    }

    private static func parseClickText(_ strippedRaw: String, lower: String) -> LocalCommand? {
        let specs: [(prefix: String, action: String, verb: String)] = [
            ("double click ", "double_click", "Double-clicked"),
            ("double-click ", "double_click", "Double-clicked"),
            ("right click ", "right_click", "Right-clicked"),
            ("right-click ", "right_click", "Right-clicked"),
            ("click on ", "click", "Clicked"),
            ("click ", "click", "Clicked"),
            ("tap on ", "click", "Clicked"),
            ("tap ", "click", "Clicked"),
        ]
        for spec in specs {
            if lower.hasPrefix(spec.prefix) {
                var target = String(strippedRaw.dropFirst(spec.prefix.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".!?\"' "))
                let tLower = target.lowercased()
                if tLower.contains(" and ") || tLower.contains(" then ") {
                    return nil
                }
                // Strip leading "the " and trailing " button"/" tab"/" link"
                if tLower.hasPrefix("the ") {
                    target = String(target.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
                for suffix in [" button", " tab", " link", " icon"] {
                    if target.lowercased().hasSuffix(suffix) && target.count > suffix.count + 1 {
                        target = String(target.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    }
                }
                guard target.count >= 2, target.count <= 60 else { return nil }
                return .clickText(query: target, clickAction: spec.action, summary: "\(spec.verb) \"\(target)\"")
            }
        }
        return nil
    }
}
