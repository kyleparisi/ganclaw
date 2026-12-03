import Foundation

/// Desktop-native presentation copy for macOS Voice Mode, kept separate from
/// iOS Drive Mode's car-oriented phrasing ("when you park", "tap").
enum MacDriveCopy {
    static func phaseTitle(phase: DrivePhase, muted: Bool, agent: String?, heardEmpty: Bool) -> String {
        let name = AgentNames.displayName(agent ?? "Agent").uppercased()
        switch phase {
        case .speaking: return "\(name) IS TALKING"
        case .thinking: return "\(name) IS THINKING"
        case _ where muted: return "PAUSED"
        case .listening: return heardEmpty ? "LISTENING" : "HEARING YOU"
        case .idle: return "READY"
        }
    }

    static func subtitle(phase: DrivePhase, muted: Bool) -> String {
        if muted { return "Mic paused · click Resume or press Space" }
        guard phase == .speaking else { return "Always listening · just talk" }
        return "Your turn when it's done · click Stop to skip"
    }

    static let detailsSaved = "Details saved to the thread."
}
