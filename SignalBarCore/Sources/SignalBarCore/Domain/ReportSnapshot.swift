import Foundation
import GRDB

/// The figures of a periodic report, without any words: the host turns them
/// into a `ReportMail` in the language of the app.
public struct ReportSnapshot: Equatable, Sendable {
    /// Domains that went down together, told about once.
    public struct Outage: Equatable, Sendable {
        public var startedAt: Date
        /// Of the domain that was down the longest.
        public var downSecs: Int
        public var isOngoing: Bool
        public var names: [String]
    }

    /// Everything that expires on one day.
    public struct Expiry: Equatable, Sendable {
        public enum Kind: Int, Sendable { case ssl, domain }

        public var kind: Kind
        /// Where that day begins.
        public var day: Date
        public var daysLeft: Int
        /// Within the days from which the app warns about it.
        public var isSoon: Bool
        public var names: [String]
    }

    public struct Domain: Equatable, Sendable {
        public var name: String
        public var summary: RangeSummary
        public var incidents: Int
        public var briefFailures: Int
    }

    /// "Daily", "Weekly" or "Monthly".
    public var label: String
    public var start: Date
    public var end: Date
    /// Least stable first; the ones nobody watched are last.
    public var domains: [Domain]
    /// At their latest check. Paused and disabled domains are in neither.
    public var up = 0
    public var down = 0
    public var monitored = 0
    /// The domains added up, by time.
    public var total: RangeSummary
    /// For each day the share of it that the worst domain was down in an
    /// incident; `nil` where nothing was watched.
    public var dayShares: [Double?]
    /// Going on first, then newest first.
    public var outages: [Outage]
    /// How often there was one, for however many domains at once.
    public var briefFailures = 0
    /// Soonest first.
    public var expiries: [Expiry]

    /// Every domain has its own moment of being checked, so what fails at once
    /// is noticed over a few minutes.
    private static let sameOutageSecs = 600

    public static func read(dbQueue: DatabaseQueue, label: String, days: Int, now: Date = Date()) throws -> ReportSnapshot {
        try dbQueue.read { db in try read(db, label: label, days: days, now: now) }
    }

    private static func read(_ db: Database, label: String, days: Int, now: Date) throws -> ReportSnapshot {
        // The days that are over and what there is of today, as in `ReportGenerator`.
        let histories = try HistoryRepository.histories(db, days: days + 1, now: now)
        let start = try HistoryRepository.start(db, days: days + 1, now: now)
        let settings = try SettingsRepository.load(db)
        let overviews = try TargetRepository.overview(db, withUptime: false).sorted {
            $0.target.name.localizedStandardCompare($1.target.name) == .orderedAscending
        }

        var snapshot = ReportSnapshot(label: label, start: start, end: now, domains: [], total: RangeSummary(), dayShares: [], outages: [], expiries: [])
        var confirmed: [(name: String, isDown: Bool, incident: IncidentRecord)] = [], brief = confirmed
        var calendar = CalendarDays(timeZone: try UptimeLedger.usedTimeZone(db).flatMap(TimeZone.init(identifier:)) ?? .current)
        var shares: [Int: Double] = [:]
        let from = Int(start.timeIntervalSince1970), until = Int(now.timeIntervalSince1970)

        for overview in overviews {
            let name = overview.target.name, history = histories[overview.id] ?? TargetHistory()
            let status = TargetStatus(overview: overview, now: now)
            if status != .paused, status != .disabled { snapshot.monitored += 1 }
            if status == .up { snapshot.up += 1 }
            if status == .down { snapshot.down += 1 }

            let incidents = history.incidents.filter { $0.isConfirmed(threshold: settings.failureAlertThreshold) }
            confirmed += incidents.map { (name, status == .down, $0) }
            brief += history.incidents.filter { !$0.isConfirmed(threshold: settings.failureAlertThreshold) }.map { (name, false, $0) }
            snapshot.domains.append(Domain(
                name: name, summary: history.summary, incidents: incidents.count,
                briefFailures: history.incidents.count - incidents.count
            ))
            snapshot.total.upSecs += history.summary.upSecs
            snapshot.total.downSecs += history.summary.downSecs
            snapshot.total.spanSecs += history.summary.spanSecs

            var hit: Set<Int> = []
            for incident in incidents {
                var time = max(incident.startedAt, from)
                while time <= min(incident.endedAt ?? until, until) {
                    let day = calendar.day(of: time)
                    hit.insert(day.key)
                    time = day.end
                }
            }
            for day in history.days where day.upSecs + day.downSecs > 0 {
                let share = hit.contains(day.day) ? Double(day.downSecs) / Double(day.upSecs + day.downSecs) : 0
                shares[day.day] = max(shares[day.day] ?? 0, share)
            }
        }

        var time = from
        while time <= until {
            let day = calendar.day(of: time)
            snapshot.dayShares.append(shares[day.key])
            time = day.end
        }
        // The names are in order already, and stay so where the figures are equal.
        snapshot.domains = snapshot.domains.enumerated().sorted {
            let (a, b) = (downShare($0.element), downShare($1.element))
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
        snapshot.outages = outages(confirmed)
        snapshot.briefFailures = outages(brief).count
        snapshot.expiries = expiries(overviews, settings: settings, now: now, calendar: calendar.calendar)
        return snapshot
    }

    /// Below zero where nothing was watched.
    private static func downShare(_ domain: Domain) -> Double {
        let watched = domain.summary.upSecs + domain.summary.downSecs
        return watched > 0 ? Double(domain.summary.downSecs) / Double(watched) : -1
    }

    private static func outages(_ incidents: [(name: String, isDown: Bool, incident: IncidentRecord)]) -> [Outage] {
        var outages: [Outage] = []
        for (name, isDown, incident) in incidents.sorted(by: { $0.incident.startedAt < $1.incident.startedAt }) {
            // A paused domain keeps its incident open, but nobody knows whether it still is.
            let isOngoing = incident.endedAt == nil && isDown
            let startedAt = Date(timeIntervalSince1970: TimeInterval(incident.startedAt))
            if let last = outages.last, startedAt.timeIntervalSince(last.startedAt) <= TimeInterval(sameOutageSecs), !last.names.contains(name) {
                outages[outages.count - 1].names.append(name)
                outages[outages.count - 1].downSecs = max(last.downSecs, incident.downSecs)
                outages[outages.count - 1].isOngoing = last.isOngoing || isOngoing
            } else {
                outages.append(Outage(startedAt: startedAt, downSecs: incident.downSecs, isOngoing: isOngoing, names: [name]))
            }
        }
        for index in outages.indices {
            outages[index].names.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        return outages.filter(\.isOngoing).reversed() + outages.filter { !$0.isOngoing }.reversed()
    }

    private static func expiries(_ overviews: [TargetOverview], settings: AppSettings, now: Date, calendar: Calendar) -> [Expiry] {
        let today = calendar.startOfDay(for: now)
        var found: [Expiry] = []
        func add(_ kind: Expiry.Kind, _ date: Date?, _ name: String, threshold: Int) {
            guard let day = date.map({ calendar.startOfDay(for: $0) }) else { return }
            if let index = found.firstIndex(where: { $0.kind == kind && $0.day == day }) {
                found[index].names.append(name)
            } else {
                let left = calendar.dateComponents([.day], from: today, to: day).day ?? 0
                found.append(Expiry(kind: kind, day: day, daysLeft: left, isSoon: left <= threshold, names: [name]))
            }
        }
        for overview in overviews {
            add(.ssl, overview.sslStatus?.expiryDate, overview.target.name, threshold: settings.sslAlertThresholdDays)
            add(.domain, overview.domainStatus?.expiryDate, overview.target.name, threshold: settings.domainAlertThresholdDays)
        }
        return found.sorted { ($0.day, $0.kind.rawValue) < ($1.day, $1.kind.rawValue) }
    }
}
