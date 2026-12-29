import Foundation
import GRDB

/// Plain-text periodic report content, with the same figures as the app's own
/// pages. Pure DB read, no networking, so it's fully testable
/// headless.
public enum ReportGenerator {
    public static func generate(dbQueue: DatabaseQueue, label: String, days: Int, now: Date = Date()) throws -> String {
        try dbQueue.read { db in try generate(db, label: label, days: days, now: now) }
    }

    private static func generate(_ db: Database, label: String, days: Int, now: Date) throws -> String {
        let targets = try Row.fetchAll(db, sql: "SELECT id, name FROM targets ORDER BY name ASC")
        guard !targets.isEmpty else {
            return "SignalBar — \(label) Report\n\nNo targets configured."
        }

        var lines = ["SignalBar — \(label) Report (last \(days) days)", ""]
        // The days that are over and what there is of today: sent just after
        // midnight, a report with today as one of its days would miss the first.
        let histories = try HistoryRepository.histories(db, days: days + 1, now: now)
        let threshold = try SettingsRepository.load(db).failureAlertThreshold

        for row in targets {
            let id: Int64 = row["id"]
            let name: String = row["name"]
            let history = histories[id] ?? TargetHistory()
            let sslExpiry = try Date.fetchOne(db, sql: "SELECT expiry_date FROM ssl_status WHERE target_id = ?", arguments: [id])
            let domainExpiry = try Date.fetchOne(db, sql: "SELECT expiry_date FROM domain_status WHERE target_id = ?", arguments: [id])

            let uptime = history.summary.uptimePercent.map { String(format: "%.2f%%", $0) } ?? "n/a"
            let incidents = history.incidents.filter { $0.isConfirmed(threshold: threshold) }.count
            let brief = history.incidents.count - incidents
            var line = "- \(name): \(uptime) uptime, \(incidents) \(incidents == 1 ? "incident" : "incidents")"
            if brief > 0 { line += ", \(brief) brief \(brief == 1 ? "failure" : "failures")" }
            if history.summary.downSecs > 0 { line += ", down for \(Self.duration(history.summary.downSecs))" }
            if let watched = history.summary.watchedPercent, watched < 95 { line += ", watched \(watched)% of the time" }
            if let sslExpiry { line += ", SSL expires \(Self.dayFormatter.string(from: sslExpiry))" }
            if let domainExpiry { line += ", domain expires \(Self.dayFormatter.string(from: domainExpiry))" }
            lines.append(line)
        }

        return lines.joined(separator: "\n")
    }

    /// "2 d 4 h", "1 h 14 min", "3 min", "40 s".
    private static func duration(_ secs: Int) -> String {
        switch secs {
        case ..<60: "\(secs) s"
        case ..<3_600: "\(secs / 60) min"
        case ..<86_400: "\(secs / 3_600) h \(secs / 60 % 60) min"
        default: "\(secs / 86_400) d \(secs / 3_600 % 24) h"
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()
}
