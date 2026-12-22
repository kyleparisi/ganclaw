import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import GanclawDesktopCore
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

enum DesktopError: LocalizedError {
    case badRequest(String)
    case forbidden(String)
    case notFound(String)
    case conflict(String)
    case internalError(String)
    case notImplemented(String)

    var statusCode: Int {
        switch self {
        case .badRequest: return 400
        case .forbidden: return 403
        case .notFound: return 404
        case .conflict: return 409
        case .internalError: return 500
        case .notImplemented: return 501
        }
    }

    var reason: String {
        switch self {
        case .badRequest: return "Bad Request"
        case .forbidden: return "Forbidden"
        case .notFound: return "Not Found"
        case .conflict: return "Conflict"
        case .internalError: return "Internal Server Error"
        case .notImplemented: return "Not Implemented"
        }
    }

    var errorDescription: String? {
        switch self {
        case .badRequest(let msg),
             .forbidden(let msg),
             .notFound(let msg),
             .conflict(let msg),
             .internalError(let msg),
             .notImplemented(let msg):
            return msg
        }
    }

    func withPrefix(_ prefix: String) -> DesktopError {
        let msg = "\(prefix)\(localizedDescription)"
        switch self {
        case .badRequest: return .badRequest(msg)
        case .forbidden: return .forbidden(msg)
        case .notFound: return .notFound(msg)
        case .conflict: return .conflict(msg)
        case .internalError: return .internalError(msg)
        case .notImplemented: return .notImplemented(msg)
        }
    }
}

/// Lock-protected pause flag readable synchronously outside the actor so menu-bar
/// pause interrupts in-flight AX walks and multi-step batches immediately.
final class PauseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var paused = false

    func isPaused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    func set(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }

    func toggle() -> Bool {
        lock.lock()
        paused.toggle()
        let v = paused
        lock.unlock()
        return v
    }
}

struct StoredRef: @unchecked Sendable {
    let element: AXUIElement
    let frame: RectDTO?
    let pid: Int32
    let role: String
    let subrole: String?
}

struct StoredSnapshot: @unchecked Sendable {
    let id: String
    let pid: Int32
    let refs: [String: StoredRef]
}

actor DesktopController {
    private let pauseFlag: PauseFlag
    private let allowSensitive: Bool
    private let frameBuffer: WarmFrameBuffer
    private var snapshotCounter: Int = 0
    private var snapshots: [StoredSnapshot] = []
    private let maxStoredSnapshots = 4
    private var actInFlight: Bool = false
    private var lastScrollDirection: ScrollDirection?
    private let onPauseChanged: (@Sendable (Bool) -> Void)?

    private static let maxStepsPerAct = 32
    private static let maxClickCount = 3
    private static let maxTypeCharsPerAct = 4000
    private static let maxSingleWaitMS = 5000
    private static let maxTotalTimeBudgetMS = 12_000
    private static let maxCoordMagnitude = 100_000.0
    private static let maxScrollMagnitude = 10_000.0
    private static let axMessagingTimeoutSec: Float = 0.75

    init(
        pauseFlag: PauseFlag = PauseFlag(),
        allowSensitive: Bool = false,
        onPauseChanged: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.pauseFlag = pauseFlag
        self.allowSensitive = allowSensitive
        self.frameBuffer = WarmFrameBuffer(isPaused: { pauseFlag.isPaused() })
        self.onPauseChanged = onPauseChanged
    }

    nonisolated func isPaused() -> Bool {
        pauseFlag.isPaused()
    }

    nonisolated func togglePaused() -> Bool {
        let next = pauseFlag.toggle()
        if next {
            frameBuffer.stop()
        }
        onPauseChanged?(next)
        return next
    }

    nonisolated func shutdown() {
        frameBuffer.stop()
    }

    nonisolated func health() -> HealthResponseDTO {
        HealthResponseDTO(
            ok: true,
            paused: pauseFlag.isPaused(),
            accessibility: AXIsProcessTrusted(),
            screenRecording: CGPreflightScreenCaptureAccess()
        )
    }

    func state() async -> StateResponseDTO {
        let perms = PermissionsDTO(
            accessibility: AXIsProcessTrusted(),
            screenRecording: CGPreflightScreenCaptureAccess()
        )
        let displays = activeDisplays()
        let cursorPt = CGEvent(source: nil)?.location ?? .zero
        let cursor = PointDTO(x: Double(cursorPt.x), y: Double(cursorPt.y))
        let (frontApp, appBundleByPID) = await MainActor.run { () -> (AppInfoDTO?, [Int32: String]) in
            var map: [Int32: String] = [:]
            for a in NSWorkspace.shared.runningApplications {
                if let bid = a.bundleIdentifier {
                    map[a.processIdentifier] = bid
                }
            }
            let front = NSWorkspace.shared.frontmostApplication.map {
                AppInfoDTO(
                    name: $0.localizedName ?? $0.bundleIdentifier ?? "pid:\($0.processIdentifier)",
                    bundleID: $0.bundleIdentifier,
                    pid: $0.processIdentifier
                )
            }
            return (front, map)
        }

        let windows = visibleWindows(frontmostPID: frontApp?.pid, bundleByPID: appBundleByPID)
        return StateResponseDTO(
            paused: pauseFlag.isPaused(),
            permissions: perms,
            displays: displays,
            cursor: cursor,
            frontmostApp: frontApp,
            windows: windows
        )
    }

    func snapshot(_ req: SnapshotRequestDTO) async throws -> SnapshotResponseDTO {
        try requireNotPaused()
        try requireAccessibility()

        let target = try await resolveTargetApp(appQuery: req.app, pid: req.pid)
        try checkSensitiveApp(name: target.name, bundleID: target.bundleID)

        let appElem = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appElem, Self.axMessagingTimeoutSec)
        let windowElem = selectTargetWindow(appElement: appElem, pid: target.pid, windowID: req.windowID)
        let rootElem = windowElem ?? appElem
        let windowTitle = axString(rootElem, kAXTitleAttribute)
        let windowFrame = axFrame(rootElem)

        let maxDepth = min(max(req.maxDepth ?? 8, 1), 16)
        let maxElements = min(max(req.maxElements ?? 200, 1), 500)
        let query = req.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let focusedElem = axFocusedElement(appElement: appElem)
        let viewport: RectDTO? = windowFrame.map {
            RectDTO(x: $0.x - 4, y: $0.y - 4, width: $0.width + 8, height: $0.height + 8)
        }

        var visited = 0
        let maxVisited = 2500
        var truncated = false
        var consecutiveAXFailures = 0
        let maxConsecutiveAXFailures = 5
        var abortedByPause = false
        var elements: [SnapshotElementDTO] = []
        var lines: [String] = []
        var refMap: [String: StoredRef] = [:]

        func walk(_ el: AXUIElement, depth: Int) {
            if pauseFlag.isPaused() {
                abortedByPause = true
                return
            }
            if elements.count >= maxElements || visited >= maxVisited || consecutiveAXFailures >= maxConsecutiveAXFailures {
                truncated = true
                return
            }
            visited += 1

            let wantChildren = depth < maxDepth
            let batch = axReadBatch(el, includeChildren: wantChildren)
            if batch.failed {
                consecutiveAXFailures += 1
                return
            }
            consecutiveAXFailures = 0

            let roleStr = batch.role ?? ""
            let subrole = batch.subrole
            let title = batch.title
            let desc = batch.description
            let isSecure = roleStr.isEmpty || Guardrails.isSecureField(role: roleStr, subrole: subrole)
            let rawVal = isSecure ? (batch.value == nil ? nil : "(redacted)") : batch.value
            let enabled = batch.enabled
            let focused: Bool = {
                if let f = focusedElem, CFEqual(f, el) { return true }
                return batch.focused
            }()
            let frame = batch.frame

            // Viewport culling: skip off-screen scrolled elements (e.g. off-screen chat history
            // or virtualized list rows) so we don't waste IPCs or exhaust maxElements off-screen.
            let isOffscreen: Bool = {
                guard depth > 0, let vp = viewport, let f = frame else { return false }
                return !Guardrails.rectsIntersect(f, vp)
            }()
            if isOffscreen && !focused {
                if !Self.alwaysDescendRoles.contains(roleStr) {
                    return
                }
            } else {
                let include = shouldIncludeElement(
                    role: roleStr,
                    title: title,
                    description: desc,
                    value: rawVal,
                    focused: focused,
                    frame: frame
                )
                if include {
                    let matchesQuery: Bool
                    if let q = query, !q.isEmpty {
                        let hay = [roleStr, subrole ?? "", title ?? "", desc ?? "", rawVal ?? ""]
                            .joined(separator: " ")
                            .lowercased()
                        matchesQuery = hay.contains(q)
                    } else {
                        matchesQuery = true
                    }
                    if matchesQuery {
                        let ref = "@e\(elements.count + 1)"
                        let dto = SnapshotElementDTO(
                            ref: ref,
                            role: roleStr.isEmpty ? "AXUnknown" : roleStr,
                            subrole: subrole,
                            title: title,
                            description: desc,
                            value: rawVal,
                            enabled: enabled,
                            focused: focused,
                            frame: frame,
                            actions: nil
                        )
                        elements.append(dto)
                        lines.append(TreeFormatter.formatLine(depth: depth, element: dto))
                        refMap[ref] = StoredRef(
                            element: el,
                            frame: frame,
                            pid: target.pid,
                            role: roleStr,
                            subrole: subrole
                        )
                    }
                }
            }

            guard wantChildren else { return }
            for child in batch.children {
                if pauseFlag.isPaused() {
                    abortedByPause = true
                    break
                }
                if elements.count >= maxElements || visited >= maxVisited || consecutiveAXFailures >= maxConsecutiveAXFailures {
                    truncated = true
                    break
                }
                walk(child, depth: depth + 1)
            }
        }

        walk(rootElem, depth: 0)
        if abortedByPause {
            try requireNotPaused()
        }

        snapshotCounter += 1
        let snapID = "s\(snapshotCounter)"
        snapshots.append(StoredSnapshot(id: snapID, pid: target.pid, refs: refMap))
        if snapshots.count > maxStoredSnapshots {
            snapshots.removeFirst(snapshots.count - maxStoredSnapshots)
        }

        return SnapshotResponseDTO(
            snapshotID: snapID,
            app: target.name,
            bundleID: target.bundleID,
            pid: target.pid,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            truncated: truncated,
            totalVisited: visited,
            tree: lines.joined(separator: "\n"),
            elements: elements
        )
    }

    func screenshot(_ req: ScreenshotRequestDTO) async throws -> ScreenshotResponseDTO {
        try requireNotPaused()
        guard CGPreflightScreenCaptureAccess() else {
            throw DesktopError.forbidden(
                "Screen Recording permission is not granted. Enable GanclawDesktop in System Settings > Privacy & Security > Screen & System Audio Recording."
            )
        }

        let scope = (req.scope?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "window"
        let maxWidth = min(max(req.maxWidth ?? 1440, 0), 4096)
        let rawQuality = req.quality ?? 0.72
        let quality = rawQuality.isFinite ? min(max(rawQuality, 0.1), 1.0) : 0.72

        // Fast path: grab from the warm SCStream frame buffer (~10-25ms) without a
        // cold SCShareableContent enumeration (~250-400ms), preserving all guardrails.
        if let fast = try await fastScreenshot(scope: scope, req: req, maxWidth: maxWidth, quality: quality) {
            return fast
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

        let filter: SCContentFilter
        let captureFrame: RectDTO
        var capturedApp: String?
        var capturedTitle: String?
        var sourceRect: CGRect?

        switch scope {
        case "window":
            let win = try await selectSCWindow(content: content, appQuery: req.app, windowID: req.windowID)
            let appName = win.owningApplication?.applicationName
            let bundleID = win.owningApplication?.bundleIdentifier
            try checkSensitiveApp(name: appName, bundleID: bundleID)
            filter = SCContentFilter(desktopIndependentWindow: win)
            captureFrame = RectDTO(
                x: Double(win.frame.origin.x),
                y: Double(win.frame.origin.y),
                width: Double(win.frame.size.width),
                height: Double(win.frame.size.height)
            )
            capturedApp = appName
            capturedTitle = win.title

        case "display":
            try checkAnyVisibleSensitiveWindow(content.windows)
            let display: SCDisplay
            if let did = req.displayID {
                guard let match = content.displays.first(where: { $0.displayID == did }) else {
                    throw DesktopError.notFound("display \(did) not found")
                }
                display = match
            } else {
                let mainID = CGMainDisplayID()
                guard let match = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                    throw DesktopError.notFound("no active display found")
                }
                display = match
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            captureFrame = RectDTO(
                x: Double(display.frame.origin.x),
                y: Double(display.frame.origin.y),
                width: Double(display.frame.size.width),
                height: Double(display.frame.size.height)
            )

        case "region":
            try checkAnyVisibleSensitiveWindow(content.windows)
            guard let region = req.region,
                  region.x.isFinite, region.y.isFinite, region.width.isFinite, region.height.isFinite,
                  region.width >= 1, region.height >= 1 else {
                throw DesktopError.badRequest("region {x, y, width, height} with finite positive width and height is required when scope is region")
            }
            let center = CGPoint(x: region.x + region.width / 2, y: region.y + region.height / 2)
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.frame.contains(center) })
                ?? content.displays.first(where: { $0.displayID == mainID })
                ?? content.displays.first
            else {
                throw DesktopError.notFound("no active display found for region")
            }
            let dispRect = RectDTO(
                x: Double(display.frame.origin.x),
                y: Double(display.frame.origin.y),
                width: Double(display.frame.size.width),
                height: Double(display.frame.size.height)
            )
            guard let clamped = Guardrails.clampRegionToDisplay(region: region, display: dispRect) else {
                throw DesktopError.badRequest("region does not intersect active display")
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            sourceRect = CGRect(x: clamped.local.x, y: clamped.local.y, width: clamped.local.width, height: clamped.local.height)
            captureFrame = clamped.global

        default:
            throw DesktopError.badRequest("invalid screenshot scope '\(scope)': want window, display, or region")
        }

        let dims = Guardrails.computeCaptureDimensions(
            frameWidth: captureFrame.width,
            frameHeight: captureFrame.height,
            maxWidth: maxWidth
        )

        let config = SCStreamConfiguration()
        config.width = dims.width
        config.height = dims.height
        config.scalesToFit = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        if let sr = sourceRect {
            config.sourceRect = sr
        }

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let jpegData = try encodeJPEG(cgImage, quality: quality)
        let actualW = cgImage.width
        let actualH = cgImage.height
        let scaleX = captureFrame.width / Double(max(actualW, 1))
        let scaleY = captureFrame.height / Double(max(actualH, 1))

        return ScreenshotResponseDTO(
            mimeType: "image/jpeg",
            dataBase64: jpegData.base64EncodedString(),
            imageWidth: actualW,
            imageHeight: actualH,
            captureFrame: captureFrame,
            coordScaleX: scaleX,
            coordScaleY: scaleY,
            app: capturedApp,
            windowTitle: capturedTitle
        )
    }

    func act(_ req: ActRequestDTO) async throws -> ActResponseDTO {
        try requireNotPaused()
        try requireAccessibility()
        guard !req.steps.isEmpty else {
            throw DesktopError.badRequest("steps must contain at least one action")
        }
        guard req.steps.count <= Self.maxStepsPerAct else {
            throw DesktopError.badRequest("too many steps (\(req.steps.count)); max \(Self.maxStepsPerAct) per call")
        }
        guard !actInFlight else {
            throw DesktopError.conflict("another desktop_act batch is already running; wait for it to finish before retrying")
        }
        actInFlight = true
        defer { actInFlight = false }

        var remainingBudgetMS = Self.maxTotalTimeBudgetMS
        var remainingTypeChars = Self.maxTypeCharsPerAct
        var results: [StepResultDTO] = []
        for (idx, step) in req.steps.enumerated() {
            try requireNotPaused()
            let action = step.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            do {
                let detail = try await executeStep(
                    step,
                    action: action,
                    snapshotID: req.snapshotID,
                    remainingBudgetMS: &remainingBudgetMS,
                    remainingTypeChars: &remainingTypeChars
                )
                results.append(StepResultDTO(step: idx, action: action, detail: detail))
            } catch let err as DesktopError {
                throw err.withPrefix("step \(idx) (\(action)): ")
            } catch {
                throw DesktopError.internalError("step \(idx) (\(action)): \(error.localizedDescription)")
            }
        }

        // All action steps already executed; report trailing capture failures in-band
        // rather than failing the request and inviting duplicate action retries.
        var trailingSnap: SnapshotResponseDTO?
        var trailingSnapErr: String?
        if req.returnSnapshot == true {
            do {
                trailingSnap = try await snapshot(SnapshotRequestDTO(app: req.snapshotApp))
            } catch {
                trailingSnapErr = error.localizedDescription
            }
        }
        var trailingShot: ScreenshotResponseDTO?
        var trailingShotErr: String?
        if req.returnScreenshot == true {
            do {
                trailingShot = try await screenshot(ScreenshotRequestDTO(
                    scope: "window",
                    app: req.snapshotApp,
                    maxWidth: req.screenshotMaxWidth
                ))
            } catch {
                trailingShotErr = error.localizedDescription
            }
        }

        return ActResponseDTO(
            completedSteps: results.count,
            results: results,
            snapshot: trailingSnap,
            screenshot: trailingShot,
            snapshotError: trailingSnapErr,
            screenshotError: trailingShotErr
        )
    }

    func clipboard(_ req: ClipboardRequestDTO) async throws -> ClipboardResponseDTO {
        try requireNotPaused()
        let action = req.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch action {
        case "get":
            let (types, text) = await MainActor.run { () -> ([String], String) in
                let pb = NSPasteboard.general
                let rawTypes = (pb.types ?? []).map { $0.rawValue }
                return (rawTypes, pb.string(forType: .string) ?? "")
            }
            if !allowSensitive && Guardrails.isSensitivePasteboard(types: types) {
                throw DesktopError.forbidden("refusing to read concealed or transient clipboard item")
            }
            return ClipboardResponseDTO(text: text)
        case "set":
            let text = req.text ?? ""
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            return ClipboardResponseDTO(text: text)
        default:
            throw DesktopError.badRequest("invalid clipboard action '\(req.action)': want get or set")
        }
    }

    // MARK: - Step execution

    private func executeStep(
        _ step: ActionStepDTO,
        action: String,
        snapshotID: String?,
        remainingBudgetMS: inout Int,
        remainingTypeChars: inout Int
    ) async throws -> String {
        switch action {
        case "activate":
            guard let appName = step.app, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DesktopError.badRequest("activate requires app")
            }
            let target = try await resolveTargetApp(appQuery: appName, pid: nil)
            try checkSensitiveApp(name: target.name, bundleID: target.bundleID)
            let alreadyFront = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
            }
            if alreadyFront {
                return "already active \(target.name) (pid=\(target.pid))"
            }
            try consumeTimeBudget(25, remaining: &remainingBudgetMS)
            let ok = await MainActor.run { () -> Bool in
                guard let running = NSRunningApplication(processIdentifier: target.pid) else { return false }
                return running.activate(options: [.activateAllWindows])
            }
            guard ok else {
                throw DesktopError.internalError("failed to activate \(target.name)")
            }
            try await sleepCheckingPause(ms: 25)
            return "activated \(target.name) (pid=\(target.pid))"

        case "click", "double_click", "right_click":
            try await checkFrontmostNotSensitive()
            let pt = try resolvePoint(step: step, snapshotID: snapshotID)
            try await checkPointNotSensitiveWindow(pt)
            let flags = try parseModifiers(step.modifiers)
            let button: String
            let rawCount: Int
            if action == "double_click" {
                button = step.button ?? "left"
                rawCount = step.count ?? 2
            } else if action == "right_click" {
                button = "right"
                rawCount = step.count ?? 1
            } else {
                button = step.button ?? "left"
                rawCount = step.count ?? 1
            }
            let count = min(max(rawCount, 1), Self.maxClickCount)
            try consumeTimeBudget(count * 22, remaining: &remainingBudgetMS)
            try await postClick(at: pt, button: button, count: count, flags: flags)
            return "\(action) at (\(formatCoord(pt.x)), \(formatCoord(pt.y)))"

        case "move":
            let pt = try resolvePoint(step: step, snapshotID: snapshotID)
            try postMouseMove(to: pt)
            return "moved to (\(formatCoord(pt.x)), \(formatCoord(pt.y)))"

        case "drag":
            try await checkFrontmostNotSensitive()
            let from = try resolvePoint(step: step, snapshotID: snapshotID)
            guard let toX = step.toX, let toY = step.toY else {
                throw DesktopError.badRequest("drag requires to_x and to_y")
            }
            let to = try validatedPoint(x: toX, y: toY)
            try await checkPointNotSensitiveWindow(from)
            try await checkPointNotSensitiveWindow(to)
            let durationMS = min(max(step.durationMS ?? 180, 20), 3000)
            try consumeTimeBudget(durationMS, remaining: &remainingBudgetMS)
            try await postDrag(from: from, to: to, durationMS: durationMS)
            return "dragged (\(formatCoord(from.x)), \(formatCoord(from.y))) -> (\(formatCoord(to.x)), \(formatCoord(to.y)))"

        case "type":
            try await checkFrontmostNotSensitive()
            try await checkFocusedElementNotSecure()
            let text = step.text ?? ""
            guard !text.isEmpty else {
                throw DesktopError.badRequest("type requires non-empty text")
            }
            guard text.count <= remainingTypeChars else {
                throw DesktopError.badRequest(
                    "type text exceeds \(Self.maxTypeCharsPerAct) total chars per desktop_act call; use desktop_clipboard set + cmd+v for longer text"
                )
            }
            let estMS = estimateTypeDurationMS(text)
            try consumeTimeBudget(estMS, remaining: &remainingBudgetMS)
            remainingTypeChars -= text.count
            try await postUnicodeText(text)
            return "typed \(text.count) char(s)"

        case "set_value":
            try await checkFrontmostNotSensitive()
            guard let refName = step.ref, !refName.isEmpty else {
                throw DesktopError.badRequest("set_value requires ref")
            }
            let stored = try resolveStoredRef(refName, snapshotID: snapshotID)
            try await checkPIDNotSensitive(stored.pid)
            if !allowSensitive && Guardrails.isSecureField(role: stored.role, subrole: stored.subrole) {
                throw DesktopError.forbidden("refusing to set_value on a secure password field")
            }
            let text = step.text ?? ""
            let err = AXUIElementSetAttributeValue(stored.element, kAXValueAttribute as CFString, text as CFTypeRef)
            guard err == .success else {
                throw DesktopError.internalError("AXUIElementSetAttributeValue failed (code \(err.rawValue))")
            }
            return "set_value on \(refName) (\(text.count) char(s))"

        case "key":
            try await checkFrontmostNotSensitive()
            try await checkFocusedElementNotSecure()
            guard let keyName = step.key, !keyName.isEmpty else {
                throw DesktopError.badRequest("key requires key name")
            }
            guard let code = KeyCodes.keyCode(for: keyName) else {
                throw DesktopError.badRequest("unknown key '\(keyName)'")
            }
            let flags = try parseModifiers(step.modifiers)
            try consumeTimeBudget(10, remaining: &remainingBudgetMS)
            try await postKey(code: code, flags: flags)
            let modDesc = (step.modifiers?.isEmpty == false) ? step.modifiers!.joined(separator: "+") + "+" : ""
            return "pressed \(modDesc)\(keyName)"

        case "scroll":
            try await checkFrontmostNotSensitive()
            if step.ref != nil || (step.x != nil && step.y != nil) {
                let pt = try resolvePoint(step: step, snapshotID: snapshotID)
                try await checkPointNotSensitiveWindow(pt)
                try postMouseMove(to: pt)
            }
            let rawDX = step.dx ?? 0
            let rawDY = step.dy ?? -240
            guard rawDX.isFinite, rawDY.isFinite else {
                throw DesktopError.badRequest("scroll deltas must be finite numbers")
            }
            let dx = Int32(clamping: Int(min(max(rawDX, -Self.maxScrollMagnitude), Self.maxScrollMagnitude).rounded()))
            let dy = Int32(clamping: Int(min(max(rawDY, -Self.maxScrollMagnitude), Self.maxScrollMagnitude).rounded()))
            try postScroll(dx: dx, dy: dy)
            return "scrolled dx=\(dx) dy=\(dy)"

        case "wait":
            let ms = min(max(step.ms ?? 200, 0), Self.maxSingleWaitMS)
            try consumeTimeBudget(ms, remaining: &remainingBudgetMS)
            try await sleepCheckingPause(ms: ms)
            return "waited \(ms)ms"

        default:
            throw DesktopError.badRequest("unknown action '\(action)'")
        }
    }

    private func estimateTypeDurationMS(_ text: String) -> Int {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var specialKeys = 0
        var utf16Units = 0
        for ch in normalized {
            if ch == "\n" || ch == "\t" {
                specialKeys += 1
            } else {
                utf16Units += String(ch).utf16.count
            }
        }
        let chunks = (utf16Units + 15) / 16
        return specialKeys * 10 + chunks * 4
    }

    private func consumeTimeBudget(_ ms: Int, remaining: inout Int) throws {
        if ms > remaining {
            throw DesktopError.badRequest("batch time budget exceeded (max \(Self.maxTotalTimeBudgetMS)ms per desktop_act call)")
        }
        remaining -= ms
    }

    private func sleepCheckingPause(ms: Int) async throws {
        var left = ms
        while left > 0 {
            try requireNotPaused()
            let slice = min(left, 100)
            try await Task.sleep(nanoseconds: UInt64(slice) * 1_000_000)
            left -= slice
        }
        try requireNotPaused()
    }

    private func checkPIDNotSensitive(_ pid: Int32) async throws {
        guard !allowSensitive, pid > 0 else { return }
        let info = await MainActor.run { () -> (String?, String?) in
            let app = NSRunningApplication(processIdentifier: pid)
            return (app?.localizedName, app?.bundleIdentifier)
        }
        try checkSensitiveApp(name: info.0, bundleID: info.1)
    }

    private func validatedPoint(x: Double, y: Double) throws -> CGPoint {
        guard x.isFinite, y.isFinite,
              abs(x) <= Self.maxCoordMagnitude, abs(y) <= Self.maxCoordMagnitude else {
            throw DesktopError.badRequest("coordinates must be finite values within ±\(Int(Self.maxCoordMagnitude))")
        }
        return CGPoint(x: x, y: y)
    }

    private func formatCoord(_ v: CGFloat) -> Int {
        Int(min(max(Double(v), -Self.maxCoordMagnitude), Self.maxCoordMagnitude).rounded())
    }

    // MARK: - Guardrails

    private func requireNotPaused() throws {
        if pauseFlag.isPaused() {
            throw DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
        }
    }

    private func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw DesktopError.forbidden(
                "Accessibility permission is not granted. Enable GanclawDesktop in System Settings > Privacy & Security > Accessibility."
            )
        }
    }

    private func checkSensitiveApp(name: String?, bundleID: String?) throws {
        if !allowSensitive && Guardrails.isSensitiveApp(name: name, bundleID: bundleID) {
            throw DesktopError.forbidden("refusing desktop automation on sensitive app '\(name ?? bundleID ?? "unknown")'")
        }
    }

    private func checkFrontmostNotSensitive() async throws {
        guard !allowSensitive else { return }
        let front = await MainActor.run { () -> (String?, String?) in
            let app = NSWorkspace.shared.frontmostApplication
            return (app?.localizedName, app?.bundleIdentifier)
        }
        try checkSensitiveApp(name: front.0, bundleID: front.1)
    }

    private func checkPointNotSensitiveWindow(_ point: CGPoint) async throws {
        guard !allowSensitive else { return }
        let bundleByPID = await MainActor.run { () -> [Int32: String] in
            var map: [Int32: String] = [:]
            for a in NSWorkspace.shared.runningApplications {
                if let bid = a.bundleIdentifier {
                    map[a.processIdentifier] = bid
                }
            }
            return map
        }
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return
        }
        // Windows are returned front-to-back; inspect the topmost window covering `point`.
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer >= 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.contains(point) else { continue }
            let pid = info[kCGWindowOwnerPID as String] as? Int32 ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String
            let bid = bundleByPID[pid]
            try checkSensitiveApp(name: owner, bundleID: bid)
            break
        }
    }

    private func checkFocusedElementNotSecure() async throws {
        guard !allowSensitive else { return }
        // Check system-wide focus first (covers floating panels and SecurityAgent sheets).
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, Self.axMessagingTimeoutSec)
        if let focused = axElement(sysWide, kAXFocusedUIElementAttribute) {
            var focusedPID: pid_t = 0
            if AXUIElementGetPid(focused, &focusedPID) == .success, focusedPID > 0 {
                let targetPID = focusedPID
                let info = await MainActor.run { () -> (String?, String?) in
                    let app = NSRunningApplication(processIdentifier: targetPID)
                    return (app?.localizedName, app?.bundleIdentifier)
                }
                try checkSensitiveApp(name: info.0, bundleID: info.1)
            }
            let role = axString(focused, kAXRoleAttribute)
            let subrole = axString(focused, kAXSubroleAttribute)
            if Guardrails.isSecureField(role: role, subrole: subrole) {
                throw DesktopError.forbidden("refusing keyboard input while a secure password field is focused")
            }
        }

        let pid = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        guard let pid else { return }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, Self.axMessagingTimeoutSec)
        guard let focused = axFocusedElement(appElement: appElem) else { return }
        let role = axString(focused, kAXRoleAttribute)
        let subrole = axString(focused, kAXSubroleAttribute)
        if Guardrails.isSecureField(role: role, subrole: subrole) {
            throw DesktopError.forbidden("refusing keyboard input while a secure password field is focused")
        }
    }

    private func checkAnyVisibleSensitiveWindow(_ windows: [SCWindow]) throws {
        guard !allowSensitive else { return }
        for w in windows where w.isOnScreen && w.frame.width >= 40 && w.frame.height >= 40 {
            if Guardrails.isSensitiveApp(
                name: w.owningApplication?.applicationName,
                bundleID: w.owningApplication?.bundleIdentifier
            ) {
                throw DesktopError.forbidden(
                    "refusing full-display capture while sensitive app '\(w.owningApplication?.applicationName ?? "unknown")' has an on-screen window"
                )
            }
        }
    }

    // MARK: - App / Window / Ref Resolution

    private func resolveTargetApp(appQuery: String?, pid: Int32?) async throws -> AppInfoDTO {
        try await MainActor.run {
            if let pid, pid > 0 {
                guard let app = NSRunningApplication(processIdentifier: pid) else {
                    throw DesktopError.notFound("no running application with pid \(pid)")
                }
                return AppInfoDTO(
                    name: app.localizedName ?? app.bundleIdentifier ?? "pid:\(pid)",
                    bundleID: app.bundleIdentifier,
                    pid: app.processIdentifier
                )
            }
            if let q = appQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                let lower = q.lowercased()
                let apps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
                if let exact = apps.first(where: {
                    $0.localizedName?.lowercased() == lower || $0.bundleIdentifier?.lowercased() == lower
                }) {
                    return AppInfoDTO(
                        name: exact.localizedName ?? exact.bundleIdentifier ?? q,
                        bundleID: exact.bundleIdentifier,
                        pid: exact.processIdentifier
                    )
                }
                if let partial = apps.first(where: {
                    ($0.localizedName?.lowercased().contains(lower) ?? false)
                        || ($0.bundleIdentifier?.lowercased().contains(lower) ?? false)
                }) {
                    return AppInfoDTO(
                        name: partial.localizedName ?? partial.bundleIdentifier ?? q,
                        bundleID: partial.bundleIdentifier,
                        pid: partial.processIdentifier
                    )
                }
                throw DesktopError.notFound("running app matching '\(q)' not found")
            }
            guard let front = NSWorkspace.shared.frontmostApplication else {
                throw DesktopError.notFound("no frontmost application")
            }
            return AppInfoDTO(
                name: front.localizedName ?? front.bundleIdentifier ?? "pid:\(front.processIdentifier)",
                bundleID: front.bundleIdentifier,
                pid: front.processIdentifier
            )
        }
    }

    private func selectSCWindow(content: SCShareableContent, appQuery: String?, windowID: UInt32?) async throws -> SCWindow {
        if let wid = windowID, wid > 0 {
            guard let match = content.windows.first(where: { $0.windowID == wid }) else {
                throw DesktopError.notFound("window \(wid) not found")
            }
            return match
        }
        let target = try await resolveTargetApp(appQuery: appQuery, pid: nil)
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == target.pid
                && $0.isOnScreen
                && $0.frame.width >= 50
                && $0.frame.height >= 50
        }
        if let match = candidates.first(where: { !($0.title?.isEmpty ?? true) }) ?? candidates.first {
            return match
        }
        throw DesktopError.notFound("no on-screen window found for app '\(target.name)'")
    }

    private func resolveStoredRef(_ ref: String, snapshotID: String?) throws -> StoredRef {
        let key = ref.hasPrefix("@") ? ref : "@\(ref)"
        if let sid = snapshotID, !sid.isEmpty {
            guard let snap = snapshots.last(where: { $0.id == sid }) else {
                throw DesktopError.notFound("snapshot '\(sid)' expired or not found; call desktop_snapshot again")
            }
            guard let stored = snap.refs[key] else {
                throw DesktopError.notFound("ref '\(key)' not found in snapshot '\(sid)'")
            }
            return stored
        }
        guard let latest = snapshots.last else {
            throw DesktopError.notFound("no snapshot cached yet; call desktop_snapshot first")
        }
        guard let stored = latest.refs[key] else {
            throw DesktopError.notFound("ref '\(key)' not found in latest snapshot '\(latest.id)'")
        }
        return stored
    }

    private func resolvePoint(step: ActionStepDTO, snapshotID: String?) throws -> CGPoint {
        if let ref = step.ref, !ref.isEmpty {
            let stored = try resolveStoredRef(ref, snapshotID: snapshotID)
            let frame = axFrame(stored.element) ?? stored.frame
            guard let f = frame, f.width > 0, f.height > 0 else {
                throw DesktopError.badRequest("ref '\(ref)' has no clickable frame")
            }
            return try validatedPoint(x: f.x + f.width / 2.0, y: f.y + f.height / 2.0)
        }
        if let x = step.x, let y = step.y {
            return try validatedPoint(x: x, y: y)
        }
        throw DesktopError.badRequest("step requires either ref or (x, y)")
    }

    private func parseModifiers(_ names: [String]?) throws -> CGEventFlags {
        do {
            return try KeyCodes.modifierFlags(for: names)
        } catch {
            throw DesktopError.badRequest(error.localizedDescription)
        }
    }

    // MARK: - CoreGraphics State & Input

    private func activeDisplays() -> [DisplayDTO] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(count)).map { did in
            let bounds = CGDisplayBounds(did)
            let mode = CGDisplayCopyDisplayMode(did)
            let scale: Double
            if let m = mode, bounds.width > 0 {
                scale = max(1.0, Double(m.pixelWidth) / Double(bounds.width))
            } else {
                scale = 1.0
            }
            return DisplayDTO(
                id: did,
                x: Double(bounds.origin.x),
                y: Double(bounds.origin.y),
                width: Double(bounds.size.width),
                height: Double(bounds.size.height),
                scale: scale,
                main: did == mainID
            )
        }
    }

    private func visibleWindows(frontmostPID: Int32?, bundleByPID: [Int32: String]) -> [WindowInfoDTO] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [WindowInfoDTO] = []
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width >= 40, rect.height >= 40 else { continue }
            let wid = info[kCGWindowNumber as String] as? UInt32 ?? 0
            let pid = info[kCGWindowOwnerPID as String] as? Int32 ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let bid = bundleByPID[pid]
            let isSensitive = !allowSensitive && Guardrails.isSensitiveApp(name: owner, bundleID: bid)
            let title = isSensitive ? nil : (info[kCGWindowName as String] as? String)
            out.append(WindowInfoDTO(
                id: wid,
                app: owner,
                bundleID: bid,
                pid: pid,
                title: title,
                frame: RectDTO(
                    x: Double(rect.origin.x),
                    y: Double(rect.origin.y),
                    width: Double(rect.size.width),
                    height: Double(rect.size.height)
                ),
                frontmost: frontmostPID != nil && pid == frontmostPID
            ))
            if out.count >= 40 { break }
        }
        return out
    }

    private func postMouseMove(to point: CGPoint) throws {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            throw DesktopError.internalError("failed to create mouseMoved event")
        }
        ev.post(tap: .cghidEventTap)
    }

    private func postClick(at point: CGPoint, button: String, count: Int, flags: CGEventFlags) async throws {
        let downType: CGEventType
        let upType: CGEventType
        let cgButton: CGMouseButton
        switch button.lowercased() {
        case "right":
            downType = .rightMouseDown
            upType = .rightMouseUp
            cgButton = .right
        case "center", "middle":
            downType = .otherMouseDown
            upType = .otherMouseUp
            cgButton = .center
        default:
            downType = .leftMouseDown
            upType = .leftMouseUp
            cgButton = .left
        }

        try postMouseMove(to: point)
        for clickIndex in 1...max(count, 1) {
            try requireNotPaused()
            guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else {
                throw DesktopError.internalError("failed to create mouse click events")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            if !flags.isEmpty {
                down.flags = flags
                up.flags = flags
            }
            down.post(tap: .cghidEventTap)
            do {
                try await Task.sleep(nanoseconds: 8_000_000)
            } catch {
                up.post(tap: .cghidEventTap)
                throw error
            }
            up.post(tap: .cghidEventTap)
            if clickIndex < count {
                try await Task.sleep(nanoseconds: 12_000_000)
            }
        }
    }

    private func postDrag(from: CGPoint, to: CGPoint, durationMS: Int) async throws {
        try postMouseMove(to: from)
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left) else {
            throw DesktopError.internalError("failed to create drag mouseDown")
        }
        down.post(tap: .cghidEventTap)

        var lastPoint = from
        do {
            let steps = max(6, min(30, durationMS / 15))
            let stepNS = UInt64(durationMS * 1_000_000 / steps)
            for i in 1...steps {
                try requireNotPaused()
                let t = CGFloat(i) / CGFloat(steps)
                let pt = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                lastPoint = pt
                if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                    drag.post(tap: .cghidEventTap)
                }
                try await Task.sleep(nanoseconds: stepNS)
            }
        } catch {
            if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: lastPoint, mouseButton: .left) {
                up.post(tap: .cghidEventTap)
            }
            throw error
        }

        guard let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left) else {
            throw DesktopError.internalError("failed to create drag mouseUp")
        }
        up.post(tap: .cghidEventTap)
    }

    private func postKey(code: CGKeyCode, flags: CGEventFlags) async throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw DesktopError.internalError("failed to create keyboard event")
        }
        if !flags.isEmpty {
            down.flags = flags
            up.flags = flags
        }
        down.post(tap: .cghidEventTap)
        do {
            try await Task.sleep(nanoseconds: 8_000_000)
        } catch {
            up.post(tap: .cghidEventTap)
            throw error
        }
        up.post(tap: .cghidEventTap)
    }

    private func postUnicodeText(_ text: String) async throws {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var buffer: [UniChar] = []

        func flushBuffer() async throws {
            guard !buffer.isEmpty else { return }
            let chunkSize = 16
            var idx = 0
            while idx < buffer.count {
                try requireNotPaused()
                let end = min(idx + chunkSize, buffer.count)
                var slice = Array(buffer[idx..<end])
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                    throw DesktopError.internalError("failed to create unicode keyboard event")
                }
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                try await Task.sleep(nanoseconds: 3_000_000)
                idx = end
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for ch in normalized {
            if ch == "\n" {
                try await flushBuffer()
                try await postKey(code: 0x24, flags: []) // Return
            } else if ch == "\t" {
                try await flushBuffer()
                try await postKey(code: 0x30, flags: []) // Tab
            } else {
                buffer.append(contentsOf: String(ch).utf16)
            }
        }
        try await flushBuffer()
    }

    private func postScroll(dx: Int32, dy: Int32) throws {
        guard let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            throw DesktopError.internalError("failed to create scroll event")
        }
        ev.post(tap: .cghidEventTap)
    }

    // MARK: - Tier 0 Fast Local Execution & Vision OCR

    /// Attempts to execute a simple voice/typed command locally in ~15–100 ms using
    /// deterministic command routing and Apple Vision ANE OCR (zero LLM calls).
    /// Returns nil when the command is open-ended or an OCR label is ambiguous/not found.
    func tryFastLocalCommand(
        _ rawInput: String,
        targetApp: String? = nil,
        lockToTargetApp: Bool = false
    ) async throws -> (summary: String, detail: String, tier: String)? {
        try requireNotPaused()
        guard let parsed = FastCommandRouter.parse(rawInput, lastScroll: lastScrollDirection) else {
            lastScrollDirection = nil
            return nil
        }

        switch parsed.command {
        case .steps(let steps, let summary):
            if lockToTargetApp, let locked = targetApp {
                try await requireFrontmostMatchesLockedApp(locked)
            }
            let res = try await act(ActRequestDTO(steps: steps))
            lastScrollDirection = parsed.scrollDirection
            let detail = res.results.map { "\($0.action): \($0.detail)" }.joined(separator: "; ")
            return (summary, detail, "local-tier0")

        case .openApp(let name, let summary):
            lastScrollDirection = nil
            // Only claim "open <name>" locally if it matches an exact running or installed app;
            // otherwise return nil so phrases like "open a new tab" or "open example.com" fall through to the LLM.
            guard let resolved = await resolveExactApp(name) else {
                return nil
            }
            try checkSensitiveApp(name: resolved.name, bundleID: resolved.bundleID)
            if lockToTargetApp, let locked = targetApp {
                let matchesName = TaskRunnerCore.appMatchesTarget(candidate: resolved.name, target: locked)
                let matchesBundle = resolved.bundleID.map {
                    TaskRunnerCore.appMatchesTarget(candidate: $0, target: locked)
                } ?? false
                if !matchesName && !matchesBundle {
                    throw DesktopError.forbidden("refusing to open '\(resolved.name)' while scoped to app '\(locked)'")
                }
            }
            let detail = try await activateOrLaunchResolvedApp(resolved)
            return (summary, detail, "local-tier0")

        case .clickText(let query, let clickAction, let summary):
            lastScrollDirection = nil
            if lockToTargetApp, let locked = targetApp {
                try await requireFrontmostMatchesLockedApp(locked)
            }
            let match: OCRMatcher.MatchResult?
            do {
                match = try await findTextLabelPoint(query: query, app: targetApp)
            } catch let err as DesktopError where err.statusCode == 404 {
                // Window not found: fall through to LLM rather than failing the task.
                return nil
            }
            guard let match else {
                return nil
            }
            let res = try await act(ActRequestDTO(steps: [
                ActionStepDTO(action: clickAction, x: match.point.x, y: match.point.y),
            ]))
            let detail = res.results.map { "\($0.action): \($0.detail)" }.joined(separator: "; ")
            return (summary, "\(detail) [ocr=\"\(match.matchedText)\"]", "vision-ocr")
        }
    }

    private func requireFrontmostMatchesLockedApp(_ lockedApp: String) async throws {
        let front = await MainActor.run { () -> (String, String?)? in
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            let name = app.localizedName ?? app.bundleIdentifier ?? ""
            return (name, app.bundleIdentifier)
        }
        guard let front else {
            throw DesktopError.forbidden("refusing input while no frontmost app matches scoped app '\(lockedApp)'")
        }
        let matchesName = TaskRunnerCore.appMatchesTarget(candidate: front.0, target: lockedApp)
        let matchesBundle = front.1.map {
            TaskRunnerCore.appMatchesTarget(candidate: $0, target: lockedApp)
        } ?? false
        if !matchesName && !matchesBundle {
            throw DesktopError.forbidden("refusing input while frontmost app '\(front.0)' does not match scoped app '\(lockedApp)'")
        }
    }

    private struct ResolvedApp {
        let name: String
        let bundleID: String?
        let runningPID: Int32?
        let appURL: URL?
    }

    /// Resolves an app by exact localized name, exact bundle ID, or exact `.app` bundle
    /// in standard macOS Applications folders (never fuzzy substring matching).
    private func resolveExactApp(_ appName: String) async -> ResolvedApp? {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bare = trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
        let lower = bare.lowercased()

        return await MainActor.run { () -> ResolvedApp? in
            let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
            if let exact = running.first(where: {
                $0.localizedName?.lowercased() == lower || $0.bundleIdentifier?.lowercased() == lower
            }) {
                return ResolvedApp(
                    name: exact.localizedName ?? exact.bundleIdentifier ?? bare,
                    bundleID: exact.bundleIdentifier,
                    runningPID: exact.processIdentifier,
                    appURL: exact.bundleURL
                )
            }

            if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
                let b = Bundle(url: byBundle)
                let name = (b?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? bare
                return ResolvedApp(name: name, bundleID: b?.bundleIdentifier, runningPID: nil, appURL: byBundle)
            }

            let fm = FileManager.default
            let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
            let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", homeApps]
            for dir in searchDirs {
                let exactURL = URL(fileURLWithPath: dir).appendingPathComponent("\(bare).app")
                if fm.fileExists(atPath: exactURL.path) {
                    let b = Bundle(url: exactURL)
                    let name = (b?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? bare
                    return ResolvedApp(name: name, bundleID: b?.bundleIdentifier, runningPID: nil, appURL: exactURL)
                }
                if let entries = try? fm.contentsOfDirectory(atPath: dir),
                   let match = entries.first(where: { $0.lowercased() == "\(lower).app" }) {
                    let matchURL = URL(fileURLWithPath: dir).appendingPathComponent(match)
                    let b = Bundle(url: matchURL)
                    let name = (b?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? bare
                    return ResolvedApp(name: name, bundleID: b?.bundleIdentifier, runningPID: nil, appURL: matchURL)
                }
            }
            return nil
        }
    }

    private func activateOrLaunchResolvedApp(_ resolved: ResolvedApp) async throws -> String {
        try requireNotPaused()
        try checkSensitiveApp(name: resolved.name, bundleID: resolved.bundleID)

        if let pid = resolved.runningPID {
            let alreadyFront = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            }
            if alreadyFront {
                return "already active \(resolved.name) (pid=\(pid))"
            }
            let ok = await MainActor.run { () -> Bool in
                guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
                return app.activate(options: [.activateAllWindows])
            }
            guard ok else {
                throw DesktopError.internalError("failed to activate \(resolved.name)")
            }
            try await sleepCheckingPause(ms: 25)
            return "activated \(resolved.name) (pid=\(pid))"
        }

        guard let url = resolved.appURL else {
            throw DesktopError.notFound("application '\(resolved.name)' not found")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        try await sleepCheckingPause(ms: 120)
        return "launched \(resolved.name)"
    }

    /// Activates an already-running app or launches an installed macOS app by exact name/bundle ID.
    func openOrActivateApp(_ appName: String) async throws -> String {
        try requireNotPaused()
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DesktopError.badRequest("app name must not be empty")
        }
        try checkSensitiveApp(name: trimmed, bundleID: trimmed)
        guard let resolved = await resolveExactApp(trimmed) else {
            throw DesktopError.notFound("application '\(trimmed)' not found")
        }
        return try await activateOrLaunchResolvedApp(resolved)
    }

    /// Runs Apple Vision ANE OCR on the active/target window and returns the logical
    /// screen point for an unambiguous exact text match, verifying the target window is
    /// actually topmost at that point and enforcing all guardrails.
    func findTextLabelPoint(query: String, app: String? = nil) async throws -> OCRMatcher.MatchResult? {
        try requireNotPaused()
        guard CGPreflightScreenCaptureAccess() else {
            return nil
        }
        guard let captured = try await captureCGImage(scope: "window", app: app, maxWidth: 1440) else {
            return nil
        }
        try requireNotPaused()
        let img = captured.image
        let frame = captured.frame
        let targetPID = captured.pid
        let observations: [OCRObservation] = try await Task.detached(priority: .userInitiated) {
            try VisionOCR.recognizeText(in: img)
        }.value
        try requireNotPaused()
        guard let match = OCRMatcher.match(query: query, in: observations, captureFrame: frame) else {
            return nil
        }
        let pt = CGPoint(x: match.point.x, y: match.point.y)
        try await checkPointNotSensitiveWindow(pt)

        // Confirm the target app's window is actually topmost at the matched point
        // (guards against SCContentFilter(desktopIndependentWindow:) reading behind an occluding window).
        let onScreen = await cgOnScreenWindows()
        for w in onScreen {
            let rect = CGRect(x: w.frame.x, y: w.frame.y, width: w.frame.width, height: w.frame.height)
            if rect.contains(pt) {
                if w.pid != targetPID {
                    return nil
                }
                break
            }
        }
        return match
    }

    /// Captures a CGImage + logical capture frame + owning PID using the warm SCStream buffer fast path
    /// (falling back to SCScreenshotManager) for Vision OCR without JPEG encode overhead.
    private func captureCGImage(scope: String, app: String?, maxWidth: Int) async throws -> (image: CGImage, frame: RectDTO, pid: Int32)? {
        let displays = activeDisplays()
        guard !displays.isEmpty else { return nil }
        let cgWindows = await cgOnScreenWindows()

        if scope == "window" {
            let target = try await resolveTargetApp(appQuery: app, pid: nil)
            try checkSensitiveApp(name: target.name, bundleID: target.bundleID)
            let matchingIndices = cgWindows.indices.filter { idx in
                let w = cgWindows[idx]
                return w.layer == 0 && w.pid == target.pid && w.frame.width >= 50 && w.frame.height >= 50
            }
            if let winIdx = matchingIndices.first(where: { !(cgWindows[$0].title?.isEmpty ?? true) }) ?? matchingIndices.first {
                let targetWin = cgWindows[winIdx]
                try checkSensitiveApp(name: targetWin.owner, bundleID: targetWin.bundleID)
                let windowsAbove = cgWindows[0..<winIdx].map(\.frame)
                if let disp = displays.first(where: { d in
                    Guardrails.canFastCropWindow(
                        targetFrame: targetWin.frame,
                        targetLayer: targetWin.layer,
                        windowsAbove: windowsAbove,
                        display: RectDTO(x: d.x, y: d.y, width: d.width, height: d.height)
                    )
                }) {
                    let dispRect = RectDTO(x: disp.x, y: disp.y, width: disp.width, height: disp.height)
                    if let clamped = Guardrails.clampRegionToDisplay(region: targetWin.frame, display: dispRect),
                       let grabbed = await frameBuffer.grabFrame(displayID: disp.id, displayFrame: dispRect, maxAge: 0.5) {
                        try requireNotPaused()
                        let postWindows = await cgOnScreenWindows()
                        if let postIdx = postWindows.firstIndex(where: { $0.id == targetWin.id }) {
                            let postWin = postWindows[postIdx]
                            try checkSensitiveApp(name: postWin.owner, bundleID: postWin.bundleID)
                            let moved = abs(postWin.frame.x - targetWin.frame.x) > 1.0
                                || abs(postWin.frame.y - targetWin.frame.y) > 1.0
                                || abs(postWin.frame.width - targetWin.frame.width) > 1.0
                                || abs(postWin.frame.height - targetWin.frame.height) > 1.0
                            let postAbove = postWindows[0..<postIdx].map(\.frame)
                            if !moved && Guardrails.canFastCropWindow(
                                targetFrame: postWin.frame,
                                targetLayer: postWin.layer,
                                windowsAbove: postAbove,
                                display: dispRect
                            ) {
                                let img = grabbed.image
                                let sx = Double(img.width) / max(dispRect.width, 1)
                                let sy = Double(img.height) / max(dispRect.height, 1)
                                let cx = max(0, min(img.width - 1, Int((clamped.local.x * sx).rounded())))
                                let cy = max(0, min(img.height - 1, Int((clamped.local.y * sy).rounded())))
                                let cw = max(1, min(img.width - cx, Int((clamped.local.width * sx).rounded())))
                                let ch = max(1, min(img.height - cy, Int((clamped.local.height * sy).rounded())))
                                if let cropped = img.cropping(to: CGRect(x: cx, y: cy, width: cw, height: ch)) {
                                    return (cropped, clamped.global, targetWin.pid)
                                }
                            }
                        }
                    }
                }
            }
        }

        // Fallback to ScreenCaptureKit one-shot capture.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let win = try await selectSCWindow(content: content, appQuery: app, windowID: nil)
        try checkSensitiveApp(name: win.owningApplication?.applicationName, bundleID: win.owningApplication?.bundleIdentifier)
        let frame = RectDTO(
            x: Double(win.frame.origin.x),
            y: Double(win.frame.origin.y),
            width: Double(win.frame.size.width),
            height: Double(win.frame.size.height)
        )
        let dims = Guardrails.computeCaptureDimensions(frameWidth: frame.width, frameHeight: frame.height, maxWidth: maxWidth)
        let cfg = SCStreamConfiguration()
        cfg.width = dims.width
        cfg.height = dims.height
        cfg.scalesToFit = true
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        let img = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: win),
            configuration: cfg
        )
        return (img, frame, win.owningApplication?.processID ?? 0)
    }

    // MARK: - Fast Warm-Buffer Screenshot

    private struct CGWindowEntry {
        let id: UInt32
        let pid: Int32
        let layer: Int
        let owner: String
        let bundleID: String?
        let title: String?
        let frame: RectDTO
    }

    private func cgOnScreenWindows() async -> [CGWindowEntry] {
        let bundleByPID = await MainActor.run { () -> [Int32: String] in
            var map: [Int32: String] = [:]
            for a in NSWorkspace.shared.runningApplications {
                if let bid = a.bundleIdentifier {
                    map[a.processIdentifier] = bid
                }
            }
            return map
        }
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [CGWindowEntry] = []
        out.reserveCapacity(list.count)
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer >= 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width >= 1, rect.height >= 1 else { continue }
            let wid = info[kCGWindowNumber as String] as? UInt32 ?? 0
            let pid = info[kCGWindowOwnerPID as String] as? Int32 ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String
            out.append(CGWindowEntry(
                id: wid,
                pid: pid,
                layer: layer,
                owner: owner,
                bundleID: bundleByPID[pid],
                title: title,
                frame: RectDTO(
                    x: Double(rect.origin.x),
                    y: Double(rect.origin.y),
                    width: Double(rect.size.width),
                    height: Double(rect.size.height)
                )
            ))
        }
        return out
    }

    private func checkAnyVisibleSensitiveWindowCG(_ windows: [CGWindowEntry]) throws {
        guard !allowSensitive else { return }
        for w in windows where w.frame.width >= 40 && w.frame.height >= 40 {
            if Guardrails.isSensitiveApp(name: w.owner, bundleID: w.bundleID) {
                throw DesktopError.forbidden(
                    "refusing full-display capture while sensitive app '\(w.owner.isEmpty ? "unknown" : w.owner)' has an on-screen window"
                )
            }
        }
    }

    private func fastScreenshot(
        scope: String,
        req: ScreenshotRequestDTO,
        maxWidth: Int,
        quality: Double
    ) async throws -> ScreenshotResponseDTO? {
        let displays = activeDisplays()
        guard !displays.isEmpty else { return nil }
        let cgWindows = await cgOnScreenWindows()

        let targetDisplay: DisplayDTO
        let captureFrame: RectDTO
        let localCropRect: RectDTO?
        var capturedApp: String?
        var capturedTitle: String?
        var targetWindowID: UInt32?
        var targetWindowFrame: RectDTO?

        switch scope {
        case "display":
            try checkAnyVisibleSensitiveWindowCG(cgWindows)
            if let did = req.displayID {
                guard let match = displays.first(where: { $0.id == did }) else {
                    throw DesktopError.notFound("display \(did) not found")
                }
                targetDisplay = match
            } else {
                guard let match = displays.first(where: { $0.main }) ?? displays.first else { return nil }
                targetDisplay = match
            }
            captureFrame = RectDTO(x: targetDisplay.x, y: targetDisplay.y, width: targetDisplay.width, height: targetDisplay.height)
            localCropRect = nil

        case "region":
            try checkAnyVisibleSensitiveWindowCG(cgWindows)
            guard let region = req.region,
                  region.x.isFinite, region.y.isFinite, region.width.isFinite, region.height.isFinite,
                  region.width >= 1, region.height >= 1 else {
                throw DesktopError.badRequest("region {x, y, width, height} with finite positive width and height is required when scope is region")
            }
            let cx = region.x + region.width / 2
            let cy = region.y + region.height / 2
            guard let disp = displays.first(where: {
                cx >= $0.x && cx <= $0.x + $0.width && cy >= $0.y && cy <= $0.y + $0.height
            }) ?? displays.first(where: { $0.main }) ?? displays.first else {
                return nil
            }
            let dispRect = RectDTO(x: disp.x, y: disp.y, width: disp.width, height: disp.height)
            guard let clamped = Guardrails.clampRegionToDisplay(region: region, display: dispRect) else {
                throw DesktopError.badRequest("region does not intersect active display")
            }
            targetDisplay = disp
            captureFrame = clamped.global
            localCropRect = clamped.local

        case "window":
            let winIdx: Int
            if let wid = req.windowID, wid > 0 {
                guard let idx = cgWindows.firstIndex(where: { $0.id == wid }) else { return nil }
                winIdx = idx
            } else {
                let target = try await resolveTargetApp(appQuery: req.app, pid: nil)
                try checkSensitiveApp(name: target.name, bundleID: target.bundleID)
                let matchingIndices = cgWindows.indices.filter { idx in
                    let w = cgWindows[idx]
                    return w.layer == 0 && w.pid == target.pid && w.frame.width >= 50 && w.frame.height >= 50
                }
                guard let chosen = matchingIndices.first(where: { !(cgWindows[$0].title?.isEmpty ?? true) })
                    ?? matchingIndices.first else {
                    return nil
                }
                winIdx = chosen
            }

            let targetWin = cgWindows[winIdx]
            try checkSensitiveApp(name: targetWin.owner, bundleID: targetWin.bundleID)

            let windowsAbove = cgWindows[0..<winIdx].map(\.frame)
            guard let disp = displays.first(where: { d in
                let dRect = RectDTO(x: d.x, y: d.y, width: d.width, height: d.height)
                return Guardrails.canFastCropWindow(
                    targetFrame: targetWin.frame,
                    targetLayer: targetWin.layer,
                    windowsAbove: windowsAbove,
                    display: dRect
                )
            }) else {
                return nil
            }
            let dispRect = RectDTO(x: disp.x, y: disp.y, width: disp.width, height: disp.height)
            guard let clamped = Guardrails.clampRegionToDisplay(region: targetWin.frame, display: dispRect) else {
                return nil
            }
            targetDisplay = disp
            captureFrame = clamped.global
            localCropRect = clamped.local
            capturedApp = targetWin.owner
            capturedTitle = targetWin.title
            targetWindowID = targetWin.id
            targetWindowFrame = targetWin.frame

        default:
            throw DesktopError.badRequest("invalid screenshot scope '\(scope)': want window, display, or region")
        }

        try requireNotPaused()
        let dispRect = RectDTO(x: targetDisplay.x, y: targetDisplay.y, width: targetDisplay.width, height: targetDisplay.height)
        guard let grabbed = await frameBuffer.grabFrame(displayID: targetDisplay.id, displayFrame: dispRect, maxAge: 0.5) else {
            return nil
        }
        try requireNotPaused()

        // Re-verify sensitive/occlusion/geometry state after grabbing the warm buffer so a window
        // that appeared or moved during the async wait can never leak into the returned image.
        let postWindows = await cgOnScreenWindows()
        try requireNotPaused()
        if scope == "display" || scope == "region" {
            try checkAnyVisibleSensitiveWindowCG(postWindows)
        } else if let wid = targetWindowID, let origFrame = targetWindowFrame {
            guard let postIdx = postWindows.firstIndex(where: { $0.id == wid }) else {
                return nil
            }
            let postWin = postWindows[postIdx]
            try checkSensitiveApp(name: postWin.owner, bundleID: postWin.bundleID)
            let moved = abs(postWin.frame.x - origFrame.x) > 1.0
                || abs(postWin.frame.y - origFrame.y) > 1.0
                || abs(postWin.frame.width - origFrame.width) > 1.0
                || abs(postWin.frame.height - origFrame.height) > 1.0
            if moved {
                return nil
            }
            let postAbove = postWindows[0..<postIdx].map(\.frame)
            guard Guardrails.canFastCropWindow(
                targetFrame: postWin.frame,
                targetLayer: postWin.layer,
                windowsAbove: postAbove,
                display: dispRect
            ) else {
                return nil
            }
        }

        var working = grabbed.image
        if let local = localCropRect {
            let sx = Double(working.width) / max(dispRect.width, 1)
            let sy = Double(working.height) / max(dispRect.height, 1)
            let cropX = max(0, min(working.width - 1, Int((local.x * sx).rounded())))
            let cropY = max(0, min(working.height - 1, Int((local.y * sy).rounded())))
            let cropW = max(1, min(working.width - cropX, Int((local.width * sx).rounded())))
            let cropH = max(1, min(working.height - cropY, Int((local.height * sy).rounded())))
            guard let cropped = working.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) else {
                return nil
            }
            working = cropped
        }

        let dims = Guardrails.computeCaptureDimensions(
            frameWidth: captureFrame.width,
            frameHeight: captureFrame.height,
            maxWidth: maxWidth
        )
        if working.width != dims.width || working.height != dims.height {
            if let resized = resizeCGImage(working, width: dims.width, height: dims.height) {
                working = resized
            }
        }

        let jpegData = try encodeJPEG(working, quality: quality)
        let actualW = working.width
        let actualH = working.height
        let scaleX = captureFrame.width / Double(max(actualW, 1))
        let scaleY = captureFrame.height / Double(max(actualH, 1))

        return ScreenshotResponseDTO(
            mimeType: "image/jpeg",
            dataBase64: jpegData.base64EncodedString(),
            imageWidth: actualW,
            imageHeight: actualH,
            captureFrame: captureFrame,
            coordScaleX: scaleX,
            coordScaleY: scaleY,
            app: capturedApp,
            windowTitle: capturedTitle
        )
    }

    private func resizeCGImage(_ img: CGImage, width: Int, height: Int) -> CGImage? {
        guard width >= 1, height >= 1 else { return nil }
        if img.width == width && img.height == height { return img }
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    // MARK: - AX Helpers

    private func selectTargetWindow(appElement: AXUIElement, pid: Int32, windowID: UInt32?) -> AXUIElement? {
        if let wid = windowID, wid > 0 {
            let cgWin = visibleWindows(frontmostPID: nil, bundleByPID: [:]).first(where: { $0.id == wid && $0.pid == pid })
            if let axWins = axWindows(appElement), !axWins.isEmpty {
                if let target = cgWin {
                    if let match = axWins.first(where: { w in
                        guard let f = axFrame(w) else { return false }
                        let close = abs(f.x - target.frame.x) < 4 && abs(f.y - target.frame.y) < 4
                            && abs(f.width - target.frame.width) < 4 && abs(f.height - target.frame.height) < 4
                        if close { return true }
                        if let t = target.title, !t.isEmpty, axString(w, kAXTitleAttribute) == t { return true }
                        return false
                    }) {
                        return match
                    }
                }
                return axWins.first
            }
        }
        if let focused = axElement(appElement, kAXFocusedWindowAttribute) {
            return focused
        }
        if let main = axElement(appElement, kAXMainWindowAttribute) {
            return main
        }
        return axWindows(appElement)?.first
    }

    private func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func axFocusedElement(appElement: AXUIElement) -> AXUIElement? {
        axElement(appElement, kAXFocusedUIElementAttribute)
    }

    private func axWindows(_ appElement: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let s = ref as? String else {
            return nil
        }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func axFrame(_ el: AXUIElement) -> RectDTO? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef,
              CFGetTypeID(pVal) == AXValueGetTypeID(),
              CFGetTypeID(sVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sVal as! AXValue, .cgSize, &sz),
              sz.width > 0, sz.height > 0 else {
            return nil
        }
        return RectDTO(x: Double(pt.x), y: Double(pt.y), width: Double(sz.width), height: Double(sz.height))
    }

    private static let snapshotAttrsWithChildren: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXFocusedAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute,
    ] as CFArray

    private static let snapshotAttrsLeaf: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXFocusedAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
    ] as CFArray

    private struct AXBatchResult {
        var failed: Bool = false
        var role: String?
        var subrole: String?
        var title: String?
        var description: String?
        var value: String?
        var enabled: Bool = true
        var focused: Bool = false
        var frame: RectDTO?
        var children: [AXUIElement] = []
    }

    /// Reads all snapshot attributes for one AXUIElement in a single Mach IPC call.
    private func axReadBatch(_ el: AXUIElement, includeChildren: Bool) -> AXBatchResult {
        var valuesRef: CFArray?
        let attrs = includeChildren ? Self.snapshotAttrsWithChildren : Self.snapshotAttrsLeaf
        let err = AXUIElementCopyMultipleAttributeValues(el, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef)
        if err == .cannotComplete {
            return AXBatchResult(failed: true)
        }
        guard err == .success, let cfArr = valuesRef else {
            return AXBatchResult(failed: false)
        }
        let count = CFArrayGetCount(cfArr)
        guard count >= 9 else {
            return AXBatchResult(failed: false)
        }

        func rawAt(_ idx: Int) -> AnyObject? {
            guard idx < count, let ptr = CFArrayGetValueAtIndex(cfArr, idx) else { return nil }
            let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(obj) == AXValueGetTypeID() {
                let axVal = obj as! AXValue
                if AXValueGetType(axVal) == .axError {
                    return nil
                }
            }
            return obj
        }

        func trimmedStringAt(_ idx: Int, maxLen: Int = 240) -> String? {
            guard let s = rawAt(idx) as? String else { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if trimmed.count > maxLen {
                return String(trimmed.prefix(maxLen))
            }
            return trimmed
        }

        // Check if role itself failed with .cannotComplete (unresponsive target app).
        if let ptr = CFArrayGetValueAtIndex(cfArr, 0) {
            let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(obj) == AXValueGetTypeID() {
                let axVal = obj as! AXValue
                if AXValueGetType(axVal) == .axError {
                    var innerErr = AXError.success
                    if AXValueGetValue(axVal, .axError, &innerErr), innerErr == .cannotComplete {
                        return AXBatchResult(failed: true)
                    }
                }
            }
        }

        var res = AXBatchResult()
        res.role = trimmedStringAt(0, maxLen: 64)
        res.subrole = trimmedStringAt(1, maxLen: 64)
        res.title = trimmedStringAt(2)
        res.description = trimmedStringAt(3)

        if let valObj = rawAt(4) {
            if let s = valObj as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    res.value = trimmed.count > 240 ? String(trimmed.prefix(240)) : trimmed
                }
            } else if let n = valObj as? NSNumber {
                res.value = n.stringValue
            }
        }

        if let en = rawAt(5) {
            if let b = en as? Bool { res.enabled = b }
            else if let n = en as? NSNumber { res.enabled = n.boolValue }
        }
        if let foc = rawAt(6) {
            if let b = foc as? Bool { res.focused = b }
            else if let n = foc as? NSNumber { res.focused = n.boolValue }
        }

        if let pVal = rawAt(7), let sVal = rawAt(8),
           CFGetTypeID(pVal) == AXValueGetTypeID(),
           CFGetTypeID(sVal) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            var sz = CGSize.zero
            if AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
               AXValueGetValue(sVal as! AXValue, .cgSize, &sz),
               sz.width > 0, sz.height > 0 {
                res.frame = RectDTO(x: Double(pt.x), y: Double(pt.y), width: Double(sz.width), height: Double(sz.height))
            }
        }

        if includeChildren && count >= 11 {
            if let vis = rawAt(9) as? [AXUIElement], !vis.isEmpty {
                res.children = vis
            } else if let all = rawAt(10) as? [AXUIElement] {
                res.children = all
            }
        }

        return res
    }

    private static let alwaysDescendRoles: Set<String> = [
        "AXApplication", "AXWindow", "AXSheet", "AXPopover", "AXDrawer",
        "AXMenu", "AXScrollArea", "AXWebArea", "AXSplitGroup",
    ]

    private static let containerRoles: Set<String> = [
        "AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea",
        "AXToolbar", "AXGenericElement", "AXUnknown",
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXLink", "AXTab", "AXTabGroup", "AXSlider",
        "AXSegmentedControl", "AXDisclosureTriangle", "AXIncrementor",
        "AXOutline", "AXTable", "AXRow", "AXCell", "AXWebArea", "AXWindow",
    ]

    private func shouldIncludeElement(
        role: String,
        title: String?,
        description: String?,
        value: String?,
        focused: Bool,
        frame: RectDTO?
    ) -> Bool {
        if focused { return true }
        if Self.interactiveRoles.contains(role) {
            return frame != nil || title != nil || description != nil || value != nil
        }
        if role == "AXStaticText" || role == "AXHeading" {
            return (value != nil && !value!.isEmpty) || (title != nil && !title!.isEmpty)
        }
        if role == "AXImage" {
            return description != nil || title != nil
        }
        if Self.containerRoles.contains(role) {
            return false
        }
        return title != nil || description != nil
    }

    // MARK: - Image Encoding

    private func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DesktopError.internalError("failed to create JPEG image destination")
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw DesktopError.internalError("failed to finalize JPEG encoding")
        }
        return data as Data
    }
}
