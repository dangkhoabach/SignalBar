import Foundation

/// Composed read-model for the Overview list — not a GRDB record itself,
/// assembled by TargetRepository from several tables per target.
public struct TargetOverview: Identifiable, Equatable, Sendable {
    public var target: Target
    public var latestCheck: CheckResult?
    public var sslStatus: SslStatus?
    public var domainStatus: DomainStatus?
    public var uptime24hPct: Double?

    public var id: Int64 { target.id ?? -1 }

    public init(target: Target, latestCheck: CheckResult?, sslStatus: SslStatus?, domainStatus: DomainStatus?, uptime24hPct: Double?) {
        self.target = target
        self.latestCheck = latestCheck
        self.sslStatus = sslStatus
        self.domainStatus = domainStatus
        self.uptime24hPct = uptime24hPct
    }
}

/// Everything the page of one domain shows.
public struct TargetDetail: Equatable, Sendable {
    public var target: Target
    public var sslStatus: SslStatus?
    public var domainStatus: DomainStatus?
    /// Of the range asked for.
    public var history: TargetHistory
    /// Every check of the day asked for, newest first.
    public var dayHistory: [CheckResult]
    /// The oldest day that is kept, like 20261229.
    public var firstDay: Int?
    /// From how many failed checks on an outage is told about, and not only counted.
    public var alertThreshold: Int
    /// How long single checks are kept; 0 is forever.
    public var retentionDays: Int
    /// While `history` still lacks days; `nil` once every check was counted.
    public var building: HistoryProgress?
    /// Every check of the last 24 hours, newest first, and the same in slots:
    /// only when that is the range.
    public var lastDay: [CheckResult] = []
    public var timeline: DayTimeline?
}
