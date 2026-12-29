import Foundation

/// How far back a history looks.
public enum HistoryRange: Int, CaseIterable, Sendable {
    /// The last 24 hours, to the second.
    case day = 1
    /// Calendar days, today included, so a figure is the sum of the days shown.
    case week = 7
    case month = 30
    case quarter = 90
    case year = 365
}

/// One domain's calendar day. What is in neither `upSecs` nor `downSecs` was
/// not watched.
public struct DayRecord: Equatable, Sendable {
    /// Like 20261229.
    public var day: Int
    public var upSecs: Int
    public var downSecs: Int
    public var checks: Int
    /// Checks made while this Mac had no connection; they count as neither.
    public var unreachable: Int
    public var averageMs: Int?
    /// Once the day is over.
    public var p95Ms: Int?
}

/// Uptime over a range: a share of the time that was watched.
public struct RangeSummary: Equatable, Sendable {
    public var upSecs = 0
    public var downSecs = 0
    public var unreachable = 0
    public var averageMs: Int?
    /// How long the range is for this domain: a younger one has less of it.
    public var spanSecs = 0

    public init(upSecs: Int = 0, downSecs: Int = 0, unreachable: Int = 0, averageMs: Int? = nil, spanSecs: Int = 0) {
        self.upSecs = upSecs
        self.downSecs = downSecs
        self.unreachable = unreachable
        self.averageMs = averageMs
        self.spanSecs = spanSecs
    }

    /// Rounded down to two decimals, so 100 means not a second down; `nil`
    /// when nothing was watched.
    public var uptimePercent: Double? {
        let watched = upSecs + downSecs
        return watched > 0 ? Double(upSecs * 10_000 / watched) / 100 : nil
    }

    /// The share of the range that was watched, in whole percent.
    public var watchedPercent: Int? {
        spanSecs > 0 ? min((upSecs + downSecs) * 100 / spanSecs, 100) : nil
    }
}

/// A run of failed checks. Checks that said nothing, and time without checks,
/// neither open nor close one. Times are whole seconds since 1970.
public struct IncidentRecord: Equatable, Sendable {
    /// `nil` until it is saved.
    public internal(set) var id: Int64?
    public var startedAt: Int
    public var lastFailedAt: Int
    /// `nil` while the domain is still down.
    public var endedAt: Int?
    /// The part of it that was watched, which is less than its length when
    /// this Mac slept through some of it.
    public var downSecs = 0
    public var failedChecks = 1
    /// Why the first check of it failed.
    public var errorMessage: String?

    /// Long enough for an alert; a shorter one is a brief failure.
    public func isConfirmed(threshold: Int) -> Bool { failedChecks >= threshold }
}

/// One domain over a range.
public struct TargetHistory: Equatable, Sendable {
    public var summary = RangeSummary()
    /// Oldest first, only days with a check; empty for the last 24 hours.
    public var days: [DayRecord] = []
    /// Newest first: all that touch the range, however early they began.
    public var incidents: [IncidentRecord] = []
}

/// How far the history has got while it is made from the checks of an earlier
/// version, in days.
public struct HistoryProgress: Equatable, Sendable {
    public var done: Int
    public var total: Int
}

/// Every domain over a range, for a list of them.
public struct OverviewHistory: Equatable, Sendable {
    /// Empty for the last 24 hours, which are drawn from the checks themselves.
    public var histories: [Int64: TargetHistory]
    /// The oldest day that is kept for any domain, like 20261229.
    public var firstDay: Int?
    /// From how many failed checks on an outage is told about, and not only counted.
    public var alertThreshold: Int
    /// `nil` once every check was counted.
    public var building: HistoryProgress?
}
