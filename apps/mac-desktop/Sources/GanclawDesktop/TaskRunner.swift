import Foundation
import GanclawDesktopCore

/// Blocks all HTTP redirects so Bearer tokens and screen payloads can never be
/// forwarded to an unexpected host.
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Autonomous local observe→decide→act GUI runner executing directly on the Mac
/// against an OpenAI-compatible low-latency LLM (default: Gemini 2.5 Flash-Lite).
actor TaskRunner {
    private let config: RunnerConfig
    private let controller: DesktopController
    private let pauseFlag: PauseFlag
    private let session: URLSession
    private let redirectDelegate = NoRedirectDelegate()
    private var inFlight: Bool = false

    init(config: RunnerConfig, controller: DesktopController, pauseFlag: PauseFlag) {
        self.config = config
        self.controller = controller
        self.pauseFlag = pauseFlag

        let urlCfg = URLSessionConfiguration.ephemeral
        urlCfg.timeoutIntervalForRequest = 20
        urlCfg.timeoutIntervalForResource = 30
        urlCfg.httpMaximumConnectionsPerHost = 2
        urlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        urlCfg.urlCache = nil
        urlCfg.httpCookieStorage = nil
        self.session = URLSession(configuration: urlCfg, delegate: redirectDelegate, delegateQueue: nil)
    }

    func run(_ req: TaskRequestDTO) async throws -> TaskResponseDTO {
        let goal = req.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else {
            throw DesktopError.badRequest("goal must not be empty")
        }
        if pauseFlag.isPaused() {
            throw DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
        }
        guard !inFlight else {
            throw DesktopError.conflict("another desktop_task is already running; wait for it to finish before retrying")
        }
        inFlight = true
        defer { inFlight = false }

        let maxSteps = TaskRunnerCore.clampMaxSteps(req.maxSteps)
        let timeoutMS = TaskRunnerCore.clampTimeoutMS(req.timeoutMS)
        let targetApp = req.app?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let totalStart = Date()
        let deadline = totalStart.addingTimeInterval(Double(timeoutMS) / 1000.0)

        // Activate requested app upfront so the first snapshot/OCR targets the right window.
        if let appName = targetApp {
            _ = try await controller.act(ActRequestDTO(steps: [ActionStepDTO(action: "activate", app: appName)]))
        }

        // Tier 0 fast path (~15-110 ms, 0 LLM calls): deterministic local commands & Apple Vision ANE OCR clicker.
        if let fast = try await controller.tryFastLocalCommand(
            goal,
            targetApp: targetApp,
            lockToTargetApp: targetApp != nil
        ) {
            let totalMS = elapsedMS(since: totalStart)
            return TaskResponseDTO(
                done: true,
                summary: fast.summary,
                iterations: 1,
                totalMS: totalMS,
                model: fast.tier,
                steps: [
                    TaskStepLogDTO(
                        iteration: 1,
                        captureMS: 0,
                        llmMS: 0,
                        actMS: totalMS,
                        usedVision: fast.tier == "vision-ocr",
                        actions: [fast.detail],
                        note: fast.summary
                    ),
                ]
            )
        }

        var logs: [TaskStepLogDTO] = []
        var forceScreenshotNext = false
        var lastSummary = ""

        func abortOrPartial(reason: String, originalError: Error?) throws -> TaskResponseDTO {
            if logs.isEmpty, let err = originalError {
                throw err
            }
            return TaskResponseDTO(
                done: false,
                summary: reason,
                iterations: logs.count,
                totalMS: elapsedMS(since: totalStart),
                model: config.model,
                steps: logs
            )
        }

        for iter in 1...maxSteps {
            if Task.isCancelled {
                return try abortOrPartial(reason: "cancelled by client disconnect", originalError: nil)
            }
            if Date() >= deadline {
                return try abortOrPartial(
                    reason: "timed out after \(elapsedMS(since: totalStart))ms (limit \(timeoutMS)ms)",
                    originalError: nil
                )
            }
            if pauseFlag.isPaused() {
                let err = DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
                return try abortOrPartial(reason: "stopped: \(err.localizedDescription)", originalError: err)
            }

            // 1. Observe (local AX snapshot + optional warm SCStream JPEG)
            let capStart = Date()
            let st = await controller.state()
            var snap: SnapshotResponseDTO?
            var captureNote: String?
            do {
                snap = try await controller.snapshot(SnapshotRequestDTO(
                    app: targetApp,
                    maxDepth: 8,
                    maxElements: 180
                ))
            } catch let err as DesktopError {
                if err.statusCode == 403 {
                    return try abortOrPartial(reason: "stopped: \(err.localizedDescription)", originalError: err)
                }
                captureNote = "snapshot unavailable: \(err.localizedDescription)"
            } catch {
                captureNote = "snapshot unavailable: \(error.localizedDescription)"
            }

            let wantVision = (req.useVision == true)
                || forceScreenshotNext
                || (snap == nil)
                || ((snap?.elements.count ?? 0) < 5)
            forceScreenshotNext = false

            var shot: ScreenshotResponseDTO?
            if wantVision {
                do {
                    shot = try await controller.screenshot(ScreenshotRequestDTO(
                        scope: "window",
                        app: targetApp,
                        maxWidth: 1024,
                        quality: 0.62
                    ))
                } catch let err as DesktopError {
                    if err.statusCode == 403 {
                        return try abortOrPartial(reason: "stopped: \(err.localizedDescription)", originalError: err)
                    }
                    if err.statusCode == 404 {
                        do {
                            shot = try await controller.screenshot(ScreenshotRequestDTO(
                                scope: "display",
                                maxWidth: 1024,
                                quality: 0.62
                            ))
                        } catch let dispErr as DesktopError where dispErr.statusCode == 403 {
                            return try abortOrPartial(reason: "stopped: \(dispErr.localizedDescription)", originalError: dispErr)
                        } catch {
                            // Continue with AX snapshot only.
                        }
                    }
                } catch {
                    // Continue with AX snapshot only.
                }
            }
            let captureMS = elapsedMS(since: capStart)

            let remainingSec = deadline.timeIntervalSinceNow
            if Task.isCancelled || remainingSec <= 0.2 {
                return try abortOrPartial(
                    reason: Task.isCancelled
                        ? "cancelled by client disconnect"
                        : "timed out after \(elapsedMS(since: totalStart))ms (limit \(timeoutMS)ms)",
                    originalError: nil
                )
            }

            // 2. Decide (single fast HTTP/2 keep-alive request to fast model)
            let screenshotMeta: String? = shot.map { s in
                String(
                    format: "%dx%d frame=(%.0f,%.0f %.0fx%.0f) scale=(%.4f,%.4f)",
                    s.imageWidth, s.imageHeight,
                    s.captureFrame.x, s.captureFrame.y, s.captureFrame.width, s.captureFrame.height,
                    s.coordScaleX, s.coordScaleY
                )
            }
            let frontDesc = st.frontmostApp.map { app -> String in
                if Guardrails.isSensitiveApp(name: app.name, bundleID: app.bundleID) {
                    return "(sensitive app)"
                }
                if let bid = app.bundleID { return "\(app.name) (\(bid))" }
                return app.name
            }
            let userPrompt = TaskRunnerCore.buildUserPrompt(
                goal: goal,
                iteration: iter,
                maxSteps: maxSteps,
                frontmostApp: frontDesc,
                windows: st.windows,
                snapshot: snap,
                screenshotMeta: screenshotMeta,
                history: logs
            )

            let llmStart = Date()
            let decision: RunnerDecision
            do {
                decision = try await queryModel(
                    userPrompt: userPrompt,
                    jpegBase64: shot?.dataBase64,
                    timeoutSeconds: min(20.0, remainingSec)
                )
            } catch {
                if logs.isEmpty {
                    throw error
                }
                let llmMS = elapsedMS(since: llmStart)
                logs.append(TaskStepLogDTO(
                    iteration: iter,
                    captureMS: captureMS,
                    llmMS: llmMS,
                    actMS: 0,
                    usedVision: shot != nil,
                    actions: [],
                    note: "llm error: \(error.localizedDescription)"
                ))
                return try abortOrPartial(
                    reason: "stopped on iteration \(iter): \(error.localizedDescription)",
                    originalError: nil
                )
            }
            let llmMS = elapsedMS(since: llmStart)

            if !decision.summary.isEmpty {
                lastSummary = decision.summary
            }

            if Task.isCancelled {
                return try abortOrPartial(reason: "cancelled by client disconnect", originalError: nil)
            }
            if Date() >= deadline {
                return try abortOrPartial(
                    reason: "timed out after \(elapsedMS(since: totalStart))ms (limit \(timeoutMS)ms)",
                    originalError: nil
                )
            }
            if pauseFlag.isPaused() {
                let err = DesktopError.forbidden("desktop control is paused (click the Ganclaw Desktop menu bar icon to resume)")
                return try abortOrPartial(reason: "stopped: \(err.localizedDescription)", originalError: err)
            }

            // 3. Act (reuse controller.act so every guardrail is enforced identically)
            let steps = decision.steps ?? []
            var actionLabels: [String] = []
            var stepNote = decision.summary.nilIfEmpty ?? captureNote
            var actMS = 0
            var stepFailed = false

            if decision.needScreenshot == true && steps.isEmpty && shot == nil {
                forceScreenshotNext = true
                stepNote = "requested screenshot"
            } else if !steps.isEmpty {
                // When the caller locked this task to a specific app, block prompt-injected
                // attempts to switch to another app or send input to a different frontmost app.
                if let lockedApp = targetApp {
                    if let violation = validateLockedAppSteps(
                        steps: steps,
                        lockedApp: lockedApp,
                        lockedBundleID: snap?.bundleID,
                        frontmost: st.frontmostApp
                    ) {
                        let err = DesktopError.forbidden(violation)
                        if logs.isEmpty {
                            throw err
                        }
                        logs.append(TaskStepLogDTO(
                            iteration: iter,
                            captureMS: captureMS,
                            llmMS: llmMS,
                            actMS: 0,
                            usedVision: shot != nil,
                            actions: [],
                            note: "blocked: \(violation)"
                        ))
                        return try abortOrPartial(reason: "stopped: \(violation)", originalError: nil)
                    }
                }

                let actStart = Date()
                do {
                    let actRes = try await controller.act(ActRequestDTO(
                        snapshotID: snap?.snapshotID,
                        steps: steps
                    ))
                    actionLabels = actRes.results.map { "\($0.action): \($0.detail)" }
                } catch let err as DesktopError {
                    if err.statusCode == 403 || err.statusCode == 409 {
                        if logs.isEmpty {
                            throw err
                        }
                        logs.append(TaskStepLogDTO(
                            iteration: iter,
                            captureMS: captureMS,
                            llmMS: llmMS,
                            actMS: elapsedMS(since: actStart),
                            usedVision: shot != nil,
                            actions: [],
                            note: "stopped: \(err.localizedDescription)"
                        ))
                        return try abortOrPartial(reason: "stopped: \(err.localizedDescription)", originalError: nil)
                    }
                    // Recoverable step error (e.g. stale @ref): feed back into history so next iteration corrects it.
                    stepNote = "action error: \(err.localizedDescription)"
                    stepFailed = true
                } catch {
                    stepNote = "action error: \(error.localizedDescription)"
                    stepFailed = true
                }
                actMS = elapsedMS(since: actStart)
            }

            logs.append(TaskStepLogDTO(
                iteration: iter,
                captureMS: captureMS,
                llmMS: llmMS,
                actMS: actMS,
                usedVision: shot != nil,
                actions: actionLabels,
                note: stepNote
            ))

            if decision.done && !stepFailed {
                return TaskResponseDTO(
                    done: true,
                    summary: lastSummary.isEmpty ? "completed" : lastSummary,
                    iterations: iter,
                    totalMS: elapsedMS(since: totalStart),
                    model: config.model,
                    steps: logs
                )
            }

            // Short settle wait (2-3 vsyncs) so UI & warm SCStream reflect the action.
            if !steps.isEmpty {
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }

        return TaskResponseDTO(
            done: false,
            summary: lastSummary.isEmpty ? "reached max_steps (\(maxSteps)) before completing goal" : lastSummary,
            iterations: maxSteps,
            totalMS: elapsedMS(since: totalStart),
            model: config.model,
            steps: logs
        )
    }

    private func validateLockedAppSteps(
        steps: [ActionStepDTO],
        lockedApp: String,
        lockedBundleID: String?,
        frontmost: AppInfoDTO?
    ) -> String? {
        for s in steps {
            let action = s.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if action == "activate" {
                let candidate = s.app ?? ""
                if !TaskRunnerCore.appMatchesTarget(candidate: candidate, target: lockedApp, targetBundleID: lockedBundleID) {
                    return "refusing to activate '\(candidate)' while desktop_task is scoped to app '\(lockedApp)'"
                }
            }
        }
        let hasDirectInput = steps.contains { s in
            let a = s.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return a != "activate" && a != "wait"
        }
        if hasDirectInput, let front = frontmost {
            let matchesName = TaskRunnerCore.appMatchesTarget(candidate: front.name, target: lockedApp, targetBundleID: lockedBundleID)
            let matchesBundle = front.bundleID.map {
                TaskRunnerCore.appMatchesTarget(candidate: $0, target: lockedApp, targetBundleID: lockedBundleID)
            } ?? false
            if !matchesName && !matchesBundle {
                return "refusing input while frontmost app '\(front.name)' does not match scoped app '\(lockedApp)'"
            }
        }
        return nil
    }

    private func queryModel(userPrompt: String, jpegBase64: String?, timeoutSeconds: TimeInterval) async throws -> RunnerDecision {
        let bodyData = try TaskRunnerCore.buildChatRequestBody(
            config: config,
            userPrompt: userPrompt,
            jpegBase64: jpegBase64
        )

        var req = URLRequest(url: config.endpointURL)
        req.httpMethod = "POST"
        req.timeoutInterval = max(1.0, timeoutSeconds)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = config.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = bodyData

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw DesktopError.internalError("runner LLM request failed: \(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw DesktopError.internalError("runner LLM returned non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let preview = TaskRunnerCore.sanitizeErrorPreview(data)
            throw DesktopError.internalError("runner LLM returned HTTP \(http.statusCode)\(preview.isEmpty ? "" : ": \(preview)")")
        }

        let content: String
        do {
            content = try TaskRunnerCore.extractChatContent(from: data)
        } catch {
            throw DesktopError.internalError("runner LLM response parse failed: \(error.localizedDescription)")
        }

        do {
            return try TaskRunnerCore.parseDecision(from: content)
        } catch {
            throw DesktopError.internalError("runner LLM returned invalid decision JSON: \(error.localizedDescription)")
        }
    }

    private func elapsedMS(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000.0).rounded()))
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
