import Foundation

/// Desktop-native presentation copy for macOS Voice Mode, kept separate from
/// iOS Drive Mode's car-oriented phrasing ("when you park", "tap").
enum MacDriveCopy {
    static func phaseTitle(phase: DrivePhase, muted: Bool, agent: String?, heardEmpty: Bool) -> String {
        let name = AgentNames.displayName(agent ?? "Agent").uppercased()
        switch phase {
        case .speaking: return "\(name) IS TALKING"
        case .thinking: return "\(name) IS THINKING"
        case _ where muted: return "MUTED"
        case .listening: return heardEmpty ? "LISTENING" : "HEARING YOU"
        case .idle: return "READY"
        }
    }

    static func subtitle(phase: DrivePhase, muted: Bool, liveRealtime: Bool = false) -> String {
        if muted { return "Mic muted · click Unmute or press Space" }
        if liveRealtime {
            return phase == .speaking
                ? "Live voice · speak anytime to interrupt"
                : "Live voice · talk naturally"
        }
        guard phase == .speaking else { return "Always listening · just talk" }
        return "Your turn when it's done · click Stop to skip"
    }

    static let detailsSaved = "Details saved to the thread."

    enum AgentMenuEntry: Equatable {
        case agent(name: String, title: String, unreadBadge: String?, selected: Bool)
        case separator
    }

    static func agentButtonLabel(agent: String?, otherUnread: Int) -> String {
        let base = "Agent: \(agent ?? "none")"
        guard otherUnread > 0 else { return base }
        return "\(base), \(otherUnread) unread in other agents"
    }

    /// Menu entries for the macOS Voice Mode agent picker: unread agents first
    /// with count badges, separated from read agents when both groups exist.
    static func agentMenuEntries(for agents: [AgentSummary], selected: String?) -> [AgentMenuEntry] {
        let unread = agents.filter { $0.unread > 0 }
        let read = agents.filter { $0.unread == 0 }
        var entries: [AgentMenuEntry] = unread.map {
            .agent(
                name: $0.name,
                title: AgentNames.displayName($0.name),
                unreadBadge: AgentSummary.unreadBadgeText($0.unread),
                selected: $0.name == selected
            )
        }
        if !unread.isEmpty && !read.isEmpty {
            entries.append(.separator)
        }
        entries.append(contentsOf: read.map {
            .agent(
                name: $0.name,
                title: AgentNames.displayName($0.name),
                unreadBadge: nil,
                selected: $0.name == selected
            )
        })
        return entries
    }
}
