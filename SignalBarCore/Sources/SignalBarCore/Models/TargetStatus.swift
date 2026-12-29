import Foundation

/// Overview row status, in the exact priority order the UI must show it in:
/// Disabled > Paused > Unchecked > Up/Down/Mac offline — same precedence the old web
/// Overview used for its filter chips.
public enum TargetStatus: String, CaseIterable, Hashable, Sendable {
    case up, down
    /// The latest check found this Mac without a network: nobody knows.
    case macOffline
    case unchecked, paused, disabled

    public init(overview: TargetOverview, now: Date = Date()) {
        if !overview.target.enabled {
            self = .disabled
        } else if overview.target.isPaused(now: now) {
            self = .paused
        } else if let latest = overview.latestCheck {
            self = latest.success ? .up : latest.isMacOffline ? .macOffline : .down
        } else {
            self = .unchecked
        }
    }

    public var label: String {
        switch self {
        case .up: "Up"
        case .down: "Down"
        case .macOffline: "Mac offline"
        case .unchecked: "Unchecked"
        case .paused: "Paused"
        case .disabled: "Disabled"
        }
    }
}
