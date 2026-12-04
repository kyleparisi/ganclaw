import Foundation

/// A local desktop notification derived from an incoming WebSocket message.
/// Pure value type with no Apple UI/notification imports so it can be
/// unit-tested directly on every platform.
struct LocalNotification: Equatable {
    var id: String
    var title: String
    var body: String
    var thread: String
    var job: String?

    /// Builds a desktop notification for an incoming message event, or nil when
    /// the message should stay silent (streaming deltas, user's own messages,
    /// routine scheduled job reports, quiet system notices, active foreground
    /// thread, or active Drive Mode thread).
    static func from(
        message m: AppMessage,
        isAppActive: Bool,
        activeRoute: Route?,
        driveAgent: String?
    ) -> LocalNotification? {
        guard m.status != .streaming, m.role != .user else { return nil }

        if m.isScheduledJob {
            guard m.status == .error, let job = m.job, !job.isEmpty else { return nil }
            let preview = plainPreview(m.text)
            let body = preview.isEmpty ? "Scheduled job failed." : preview
            return LocalNotification(
                id: "msg-\(m.id)",
                title: "\(AgentNames.displayName(m.thread)) · \(AgentNames.displayName(job)) failed",
                body: body,
                thread: m.thread,
                job: job
            )
        }

        // Only agent replies (not informational system notices like
        // "Started a new conversation." or restart notices) trigger banners.
        guard m.role == .agent else { return nil }
        if driveAgent == m.thread { return nil }
        if isAppActive, activeRoute == .thread(m.thread) { return nil }

        let body = messageBody(for: m)
        guard !body.isEmpty else { return nil }

        return LocalNotification(
            id: "msg-\(m.id)",
            title: AgentNames.displayName(m.thread),
            body: body,
            thread: m.thread,
            job: nil
        )
    }

    private static func messageBody(for m: AppMessage) -> String {
        let preview = plainPreview(m.text)
        if !preview.isEmpty { return preview }
        if !m.files.isEmpty {
            return m.files.count == 1 ? "Sent \(m.files[0].name)" : "Sent \(m.files.count) files"
        }
        if m.status == .error { return "Ran into a problem." }
        return ""
    }

    /// Strips basic Markdown formatting, collapses whitespace, and caps length
    /// so macOS notification banners stay crisp and readable.
    static func plainPreview(_ text: String, maxLength: Int = 180) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let rendered: String
        if let attributed = try? AttributedString(
            markdown: trimmed,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            rendered = String(attributed.characters)
        } else {
            rendered = trimmed
        }

        let collapsed = rendered
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard collapsed.count > maxLength else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return collapsed[..<idx].trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Serializes and coalesces async badge updates so overlapping calls never
/// apply an older unread count after a newer update has been requested.
@MainActor
final class BadgeUpdateCoalescer {
    private var pending: Int?
    private var running = false

    func submit(_ count: Int, apply: @escaping @MainActor (Int) async -> Void) async {
        pending = count
        guard !running else { return }
        running = true
        defer { running = false }

        while let next = pending {
            pending = nil
            await apply(next)
        }
    }
}
