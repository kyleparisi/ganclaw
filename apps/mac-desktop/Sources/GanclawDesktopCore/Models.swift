import Foundation

public struct RectDTO: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct PointDTO: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct PermissionsDTO: Codable, Equatable, Sendable {
    public var accessibility: Bool
    public var screenRecording: Bool

    public init(accessibility: Bool, screenRecording: Bool) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
    }

    enum CodingKeys: String, CodingKey {
        case accessibility
        case screenRecording = "screen_recording"
    }
}

public struct HealthResponseDTO: Codable, Equatable, Sendable {
    public var ok: Bool
    public var paused: Bool
    public var accessibility: Bool
    public var screenRecording: Bool

    public init(ok: Bool, paused: Bool, accessibility: Bool, screenRecording: Bool) {
        self.ok = ok
        self.paused = paused
        self.accessibility = accessibility
        self.screenRecording = screenRecording
    }

    enum CodingKeys: String, CodingKey {
        case ok, paused, accessibility
        case screenRecording = "screen_recording"
    }
}

public struct DisplayDTO: Codable, Equatable, Sendable {
    public var id: UInt32
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var scale: Double
    public var main: Bool

    public init(id: UInt32, x: Double, y: Double, width: Double, height: Double, scale: Double, main: Bool) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.scale = scale
        self.main = main
    }
}

public struct AppInfoDTO: Codable, Equatable, Sendable {
    public var name: String
    public var bundleID: String?
    public var pid: Int32

    public init(name: String, bundleID: String?, pid: Int32) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
    }

    enum CodingKeys: String, CodingKey {
        case name
        case bundleID = "bundle_id"
        case pid
    }
}

public struct WindowInfoDTO: Codable, Equatable, Sendable {
    public var id: UInt32
    public var app: String
    public var bundleID: String?
    public var pid: Int32
    public var title: String?
    public var frame: RectDTO
    public var frontmost: Bool

    public init(id: UInt32, app: String, bundleID: String?, pid: Int32, title: String?, frame: RectDTO, frontmost: Bool) {
        self.id = id
        self.app = app
        self.bundleID = bundleID
        self.pid = pid
        self.title = title
        self.frame = frame
        self.frontmost = frontmost
    }

    enum CodingKeys: String, CodingKey {
        case id, app
        case bundleID = "bundle_id"
        case pid, title, frame, frontmost
    }
}

public struct StateResponseDTO: Codable, Equatable, Sendable {
    public var paused: Bool
    public var permissions: PermissionsDTO
    public var displays: [DisplayDTO]
    public var cursor: PointDTO
    public var frontmostApp: AppInfoDTO?
    public var windows: [WindowInfoDTO]

    public init(
        paused: Bool,
        permissions: PermissionsDTO,
        displays: [DisplayDTO],
        cursor: PointDTO,
        frontmostApp: AppInfoDTO?,
        windows: [WindowInfoDTO]
    ) {
        self.paused = paused
        self.permissions = permissions
        self.displays = displays
        self.cursor = cursor
        self.frontmostApp = frontmostApp
        self.windows = windows
    }

    enum CodingKeys: String, CodingKey {
        case paused, permissions, displays, cursor
        case frontmostApp = "frontmost_app"
        case windows
    }
}

public struct SnapshotRequestDTO: Codable, Equatable, Sendable {
    public var app: String?
    public var pid: Int32?
    public var windowID: UInt32?
    public var query: String?
    public var maxDepth: Int?
    public var maxElements: Int?

    public init(
        app: String? = nil,
        pid: Int32? = nil,
        windowID: UInt32? = nil,
        query: String? = nil,
        maxDepth: Int? = nil,
        maxElements: Int? = nil
    ) {
        self.app = app
        self.pid = pid
        self.windowID = windowID
        self.query = query
        self.maxDepth = maxDepth
        self.maxElements = maxElements
    }

    enum CodingKeys: String, CodingKey {
        case app, pid
        case windowID = "window_id"
        case query
        case maxDepth = "max_depth"
        case maxElements = "max_elements"
    }
}

public struct SnapshotElementDTO: Codable, Equatable, Sendable {
    public var ref: String
    public var role: String
    public var subrole: String?
    public var title: String?
    public var description: String?
    public var value: String?
    public var enabled: Bool
    public var focused: Bool
    public var frame: RectDTO?
    public var actions: [String]?

    public init(
        ref: String,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        frame: RectDTO? = nil,
        actions: [String]? = nil
    ) {
        self.ref = ref
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.value = value
        self.enabled = enabled
        self.focused = focused
        self.frame = frame
        self.actions = actions
    }
}

public struct SnapshotResponseDTO: Codable, Equatable, Sendable {
    public var snapshotID: String
    public var app: String
    public var bundleID: String?
    public var pid: Int32
    public var windowTitle: String?
    public var windowFrame: RectDTO?
    public var truncated: Bool
    public var totalVisited: Int
    public var tree: String
    public var elements: [SnapshotElementDTO]

    public init(
        snapshotID: String,
        app: String,
        bundleID: String?,
        pid: Int32,
        windowTitle: String?,
        windowFrame: RectDTO?,
        truncated: Bool,
        totalVisited: Int,
        tree: String,
        elements: [SnapshotElementDTO]
    ) {
        self.snapshotID = snapshotID
        self.app = app
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.truncated = truncated
        self.totalVisited = totalVisited
        self.tree = tree
        self.elements = elements
    }

    enum CodingKeys: String, CodingKey {
        case snapshotID = "snapshot_id"
        case app
        case bundleID = "bundle_id"
        case pid
        case windowTitle = "window_title"
        case windowFrame = "window_frame"
        case truncated
        case totalVisited = "total_visited"
        case tree, elements
    }
}

public struct ScreenshotRequestDTO: Codable, Equatable, Sendable {
    public var scope: String?
    public var app: String?
    public var windowID: UInt32?
    public var displayID: UInt32?
    public var region: RectDTO?
    public var maxWidth: Int?
    public var quality: Double?

    public init(
        scope: String? = nil,
        app: String? = nil,
        windowID: UInt32? = nil,
        displayID: UInt32? = nil,
        region: RectDTO? = nil,
        maxWidth: Int? = nil,
        quality: Double? = nil
    ) {
        self.scope = scope
        self.app = app
        self.windowID = windowID
        self.displayID = displayID
        self.region = region
        self.maxWidth = maxWidth
        self.quality = quality
    }

    enum CodingKeys: String, CodingKey {
        case scope, app
        case windowID = "window_id"
        case displayID = "display_id"
        case region
        case maxWidth = "max_width"
        case quality
    }
}

public struct ScreenshotResponseDTO: Codable, Equatable, Sendable {
    public var mimeType: String
    public var dataBase64: String
    public var imageWidth: Int
    public var imageHeight: Int
    public var captureFrame: RectDTO
    public var coordScaleX: Double
    public var coordScaleY: Double
    public var app: String?
    public var windowTitle: String?

    public init(
        mimeType: String,
        dataBase64: String,
        imageWidth: Int,
        imageHeight: Int,
        captureFrame: RectDTO,
        coordScaleX: Double,
        coordScaleY: Double,
        app: String?,
        windowTitle: String?
    ) {
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.captureFrame = captureFrame
        self.coordScaleX = coordScaleX
        self.coordScaleY = coordScaleY
        self.app = app
        self.windowTitle = windowTitle
    }

    enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type"
        case dataBase64 = "data_base64"
        case imageWidth = "image_width"
        case imageHeight = "image_height"
        case captureFrame = "capture_frame"
        case coordScaleX = "coord_scale_x"
        case coordScaleY = "coord_scale_y"
        case app
        case windowTitle = "window_title"
    }
}

public struct ActionStepDTO: Codable, Equatable, Sendable {
    public var action: String
    public var app: String?
    public var ref: String?
    public var x: Double?
    public var y: Double?
    public var toX: Double?
    public var toY: Double?
    public var button: String?
    public var count: Int?
    public var text: String?
    public var key: String?
    public var modifiers: [String]?
    public var dx: Double?
    public var dy: Double?
    public var ms: Int?
    public var durationMS: Int?

    public init(
        action: String,
        app: String? = nil,
        ref: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        button: String? = nil,
        count: Int? = nil,
        text: String? = nil,
        key: String? = nil,
        modifiers: [String]? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        ms: Int? = nil,
        durationMS: Int? = nil
    ) {
        self.action = action
        self.app = app
        self.ref = ref
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.button = button
        self.count = count
        self.text = text
        self.key = key
        self.modifiers = modifiers
        self.dx = dx
        self.dy = dy
        self.ms = ms
        self.durationMS = durationMS
    }

    enum CodingKeys: String, CodingKey {
        case action, app, ref, x, y
        case toX = "to_x"
        case toY = "to_y"
        case button, count, text, key, modifiers, dx, dy, ms
        case durationMS = "duration_ms"
    }
}

public struct ActRequestDTO: Codable, Equatable, Sendable {
    public var snapshotID: String?
    public var steps: [ActionStepDTO]
    public var returnSnapshot: Bool?
    public var returnScreenshot: Bool?
    public var snapshotApp: String?
    public var screenshotMaxWidth: Int?

    public init(
        snapshotID: String? = nil,
        steps: [ActionStepDTO],
        returnSnapshot: Bool? = nil,
        returnScreenshot: Bool? = nil,
        snapshotApp: String? = nil,
        screenshotMaxWidth: Int? = nil
    ) {
        self.snapshotID = snapshotID
        self.steps = steps
        self.returnSnapshot = returnSnapshot
        self.returnScreenshot = returnScreenshot
        self.snapshotApp = snapshotApp
        self.screenshotMaxWidth = screenshotMaxWidth
    }

    enum CodingKeys: String, CodingKey {
        case snapshotID = "snapshot_id"
        case steps
        case returnSnapshot = "return_snapshot"
        case returnScreenshot = "return_screenshot"
        case snapshotApp = "snapshot_app"
        case screenshotMaxWidth = "screenshot_max_width"
    }
}

public struct StepResultDTO: Codable, Equatable, Sendable {
    public var step: Int
    public var action: String
    public var detail: String

    public init(step: Int, action: String, detail: String) {
        self.step = step
        self.action = action
        self.detail = detail
    }
}

public struct ActResponseDTO: Codable, Equatable, Sendable {
    public var completedSteps: Int
    public var results: [StepResultDTO]
    public var snapshot: SnapshotResponseDTO?
    public var screenshot: ScreenshotResponseDTO?
    public var snapshotError: String?
    public var screenshotError: String?

    public init(
        completedSteps: Int,
        results: [StepResultDTO],
        snapshot: SnapshotResponseDTO? = nil,
        screenshot: ScreenshotResponseDTO? = nil,
        snapshotError: String? = nil,
        screenshotError: String? = nil
    ) {
        self.completedSteps = completedSteps
        self.results = results
        self.snapshot = snapshot
        self.screenshot = screenshot
        self.snapshotError = snapshotError
        self.screenshotError = screenshotError
    }

    enum CodingKeys: String, CodingKey {
        case completedSteps = "completed_steps"
        case results, snapshot, screenshot
        case snapshotError = "snapshot_error"
        case screenshotError = "screenshot_error"
    }
}

public struct ClipboardRequestDTO: Codable, Equatable, Sendable {
    public var action: String
    public var text: String?
}

public struct ClipboardResponseDTO: Codable, Equatable, Sendable {
    public var text: String

    public init(text: String) {
        self.text = text
    }
}

public struct ErrorResponseDTO: Codable, Equatable, Sendable {
    public var error: String

    public init(_ error: String) {
        self.error = error
    }
}

public struct TaskRequestDTO: Codable, Equatable, Sendable {
    public var goal: String
    public var app: String?
    public var maxSteps: Int?
    public var useVision: Bool?
    public var timeoutMS: Int?

    public init(
        goal: String,
        app: String? = nil,
        maxSteps: Int? = nil,
        useVision: Bool? = nil,
        timeoutMS: Int? = nil
    ) {
        self.goal = goal
        self.app = app
        self.maxSteps = maxSteps
        self.useVision = useVision
        self.timeoutMS = timeoutMS
    }

    enum CodingKeys: String, CodingKey {
        case goal, app
        case maxSteps = "max_steps"
        case useVision = "use_vision"
        case timeoutMS = "timeout_ms"
    }
}

public struct TaskStepLogDTO: Codable, Equatable, Sendable {
    public var iteration: Int
    public var captureMS: Int
    public var llmMS: Int
    public var actMS: Int
    public var usedVision: Bool
    public var actions: [String]
    public var note: String?

    public init(
        iteration: Int,
        captureMS: Int,
        llmMS: Int,
        actMS: Int,
        usedVision: Bool,
        actions: [String],
        note: String? = nil
    ) {
        self.iteration = iteration
        self.captureMS = captureMS
        self.llmMS = llmMS
        self.actMS = actMS
        self.usedVision = usedVision
        self.actions = actions
        self.note = note
    }

    enum CodingKeys: String, CodingKey {
        case iteration
        case captureMS = "capture_ms"
        case llmMS = "llm_ms"
        case actMS = "act_ms"
        case usedVision = "used_vision"
        case actions, note
    }
}

public struct TaskResponseDTO: Codable, Equatable, Sendable {
    public var done: Bool
    public var summary: String
    public var iterations: Int
    public var totalMS: Int
    public var model: String
    public var steps: [TaskStepLogDTO]

    public init(
        done: Bool,
        summary: String,
        iterations: Int,
        totalMS: Int,
        model: String,
        steps: [TaskStepLogDTO]
    ) {
        self.done = done
        self.summary = summary
        self.iterations = iterations
        self.totalMS = totalMS
        self.model = model
        self.steps = steps
    }

    enum CodingKeys: String, CodingKey {
        case done, summary, iterations
        case totalMS = "total_ms"
        case model, steps
    }
}

