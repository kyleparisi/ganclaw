import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import GanclawDesktopCore
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// On-demand warm `SCStream` frame buffer that keeps the latest GPU frame hot
/// for a display while computer-use is active, then automatically stops after
/// `idleTimeoutSeconds` so idle CPU/GPU cost is zero.
final class WarmFrameBuffer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let isPaused: @Sendable () -> Bool
    private let sampleQueue = DispatchQueue(label: "dev.ganclaw.desktop.scstream", qos: .userInteractive)
    private var generation: UInt64 = 0
    private var stream: SCStream?
    private var activeDisplayID: CGDirectDisplayID?
    private var startTask: Task<Void, Never>?
    private var startingDisplayID: CGDirectDisplayID?
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestFrameTime: Date = .distantPast
    private var startBackoffUntil: Date = .distantPast
    private var firstFrameWaiters: [(id: UUID, cont: CheckedContinuation<CVPixelBuffer?, Never>)] = []
    private var idleTimer: DispatchSourceTimer?
    private let idleTimeoutSeconds: Double = 15.0
    private let failureBackoffSeconds: Double = 5.0

    init(isPaused: @escaping @Sendable () -> Bool = { false }) {
        self.isPaused = isPaused
        super.init()
    }

    /// Returns the latest warm CGImage for `displayID` (starting the on-demand
    /// stream if needed) provided the cached frame is no older than `maxAge`
    /// seconds. Returns nil when paused, backed off after a start failure, or
    /// when no fresh frame is available so callers fall back to `SCScreenshotManager`.
    func grabFrame(
        displayID: CGDirectDisplayID,
        displayFrame: RectDTO,
        maxAge: TimeInterval = 1.0
    ) async -> (image: CGImage, frame: RectDTO)? {
        guard !isPaused() else { return nil }
        resetIdleTimer()

        if let existing = currentPixelBuffer(for: displayID, maxAge: maxAge),
           !isPaused(),
           let img = cgImage(from: existing) {
            return (img, displayFrame)
        }

        let startDecision: (backedOff: Bool, task: Task<Void, Never>?) = lock.withLock {
            if stream != nil && activeDisplayID == displayID {
                return (false, nil)
            }
            if Date() < startBackoffUntil {
                return (true, nil)
            }
            if let existing = startTask, startingDisplayID == displayID {
                return (false, existing)
            }
            let task = Task<Void, Never> { [weak self] in
                await self?.startStream(displayID: displayID)
                return
            }
            startTask = task
            startingDisplayID = displayID
            return (false, task)
        }
        if startDecision.backedOff {
            return nil
        }

        if let task = startDecision.task {
            await task.value
            lock.withLock {
                if startingDisplayID == displayID {
                    startTask = nil
                    startingDisplayID = nil
                }
            }
        }

        guard !isPaused() else { return nil }

        if let buf = currentPixelBuffer(for: displayID, maxAge: maxAge),
           let img = cgImage(from: buf) {
            return (img, displayFrame)
        }

        // Wait briefly for the first frame from a freshly started stream.
        let waited = await waitForNextFrame(for: displayID, maxAge: maxAge, timeoutMS: 350)
        guard !isPaused() else { return nil }
        if let buf = waited, let img = cgImage(from: buf) {
            return (img, displayFrame)
        }
        return nil
    }

    func stop() {
        let (toStop, waiters): (SCStream?, [(id: UUID, cont: CheckedContinuation<CVPixelBuffer?, Never>)]) = lock.withLock {
            generation &+= 1
            idleTimer?.cancel()
            idleTimer = nil
            let s = stream
            stream = nil
            activeDisplayID = nil
            latestPixelBuffer = nil
            latestFrameTime = .distantPast
            let w = firstFrameWaiters
            firstFrameWaiters.removeAll()
            return (s, w)
        }
        for w in waiters {
            w.cont.resume(returning: nil)
        }
        if let s = toStop {
            Task { try? await s.stopCapture() }
        }
    }

    private func startStream(displayID: CGDirectDisplayID) async {
        guard !isPaused() else { return }

        let (prevStream, waiters, gen): (SCStream?, [(id: UUID, cont: CheckedContinuation<CVPixelBuffer?, Never>)], UInt64) = lock.withLock {
            generation &+= 1
            let g = generation
            let prev = stream
            stream = nil
            activeDisplayID = nil
            latestPixelBuffer = nil
            latestFrameTime = .distantPast
            let w = firstFrameWaiters
            firstFrameWaiters.removeAll()
            return (prev, w, g)
        }
        for w in waiters {
            w.cont.resume(returning: nil)
        }
        if let prev = prevStream {
            try? await prev.stopCapture()
        }

        guard !isPaused() else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !isPaused() else { return }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                recordStartFailure()
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = max(1, Int(display.frame.width.rounded()))
            cfg.height = max(1, Int(display.frame.height.rounded()))
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.queueDepth = 4
            cfg.showsCursor = false
            cfg.scalesToFit = true

            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            try await s.startCapture()

            let accepted: Bool = lock.withLock {
                guard self.generation == gen, !isPaused() else { return false }
                self.stream = s
                self.activeDisplayID = displayID
                self.startBackoffUntil = .distantPast
                return true
            }
            if !accepted {
                try? await s.stopCapture()
                return
            }
            resetIdleTimer()
        } catch {
            recordStartFailure()
        }
    }

    private func recordStartFailure() {
        lock.withLock {
            startBackoffUntil = Date().addingTimeInterval(failureBackoffSeconds)
        }
    }

    private func currentPixelBuffer(for displayID: CGDirectDisplayID, maxAge: TimeInterval) -> CVPixelBuffer? {
        lock.withLock {
            guard stream != nil,
                  activeDisplayID == displayID,
                  let buf = latestPixelBuffer,
                  Date().timeIntervalSince(latestFrameTime) <= maxAge else {
                return nil
            }
            return buf
        }
    }

    private func waitForNextFrame(for displayID: CGDirectDisplayID, maxAge: TimeInterval, timeoutMS: Int) async -> CVPixelBuffer? {
        let waiterID = UUID()
        return await withCheckedContinuation { (cont: CheckedContinuation<CVPixelBuffer?, Never>) in
            let immediate: (done: Bool, buf: CVPixelBuffer?) = lock.withLock {
                guard stream != nil, activeDisplayID == displayID, !isPaused() else {
                    return (true, nil)
                }
                if let buf = latestPixelBuffer, Date().timeIntervalSince(latestFrameTime) <= maxAge {
                    return (true, buf)
                }
                firstFrameWaiters.append((id: waiterID, cont: cont))
                return (false, nil)
            }
            if immediate.done {
                cont.resume(returning: immediate.buf)
                return
            }
            sampleQueue.asyncAfter(deadline: .now() + .milliseconds(timeoutMS)) { [weak self] in
                guard let self else { return }
                let timedOut: CheckedContinuation<CVPixelBuffer?, Never>? = self.lock.withLock {
                    guard let idx = self.firstFrameWaiters.firstIndex(where: { $0.id == waiterID }) else {
                        return nil
                    }
                    return self.firstFrameWaiters.remove(at: idx).cont
                }
                timedOut?.resume(returning: nil)
            }
        }
    }

    private func resetIdleTimer() {
        lock.withLock {
            idleTimer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: sampleQueue)
            t.schedule(deadline: .now() + idleTimeoutSeconds)
            t.setEventHandler { [weak self] in
                self?.stop()
            }
            t.resume()
            idleTimer = t
        }
    }

    private func cgImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var img: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &img)
        guard status == noErr else { return nil }
        return img
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else {
            return
        }
        let status: SCFrameStatus? = {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int else {
                return nil
            }
            return SCFrameStatus(rawValue: statusRaw)
        }()

        // On static screens SCStream emits `.idle` frames without a new pixel buffer;
        // refresh latestFrameTime so the cached complete frame stays warm.
        if status == .idle {
            let (buf, waiters): (CVPixelBuffer?, [(id: UUID, cont: CheckedContinuation<CVPixelBuffer?, Never>)]) = lock.withLock {
                guard self.stream === stream, !isPaused(), let existing = latestPixelBuffer else {
                    return (nil, [])
                }
                latestFrameTime = Date()
                let w = firstFrameWaiters
                firstFrameWaiters.removeAll()
                return (existing, w)
            }
            if let buf {
                for w in waiters { w.cont.resume(returning: buf) }
            }
            return
        }

        // Ignore blank/suspended/started/stopped frames; only cache complete frames.
        if let status, status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let waiters: [(id: UUID, cont: CheckedContinuation<CVPixelBuffer?, Never>)] = lock.withLock {
            guard self.stream === stream, !isPaused() else { return [] }
            latestPixelBuffer = pixelBuffer
            latestFrameTime = Date()
            let w = firstFrameWaiters
            firstFrameWaiters.removeAll()
            return w
        }
        for w in waiters {
            w.cont.resume(returning: pixelBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let shouldReset: Bool = lock.withLock { self.stream === stream }
        if shouldReset {
            stop()
        }
    }
}
