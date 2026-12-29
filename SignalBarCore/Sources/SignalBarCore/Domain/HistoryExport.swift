import Foundation
import GRDB

/// What of a domain's history goes into a file.
public enum HistoryExport: CaseIterable, Sendable {
    /// A table, one row for each day.
    case days
    case incidents
    case checks
    /// All of the above and the totals, as JSON.
    case everything

    /// The last 24 hours are parts of two days, which would not add up to
    /// what the app shows.
    public static func available(for range: HistoryRange) -> [HistoryExport] {
        allCases.filter { $0 != .days || range != .day }
    }

    public var isJSON: Bool { self == .everything }
}

extension HistoryRepository {
    /// Checks read at a time, so a check waiting to be saved never waits for
    /// a whole year of them.
    private static let exportBatchSize = 5_000

    /// Writes the history of one domain to `url`, with the same figures as the
    /// app shows. The file appears once it is complete; one that is already
    /// there stays as it was if anything goes wrong.
    public func export(_ export: HistoryExport, targetId: Int64, range: HistoryRange, to url: URL, now: Date = Date()) async throws {
        let subject = try await dbQueue.read { db in try ExportSubject(db, targetId: targetId, range: range, now: now) }
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = folder.appendingPathComponent(url.lastPathComponent)
        try Data().write(to: draft)
        let file = try FileHandle(forWritingTo: draft)
        defer { try? file.close() }

        switch export {
        case .days: try file.write(contentsOf: Data(subject.daysTable.utf8))
        case .incidents: try file.write(contentsOf: Data(subject.incidentsTable.utf8))
        case .checks:
            try file.write(contentsOf: Data(ExportSubject.table(header: ExportSubject.checkColumns, rows: []).utf8))
            try await eachBatchOfChecks(of: subject) { checks in
                let rows = checks.map { ExportSubject.line(subject.columns(of: $0)) }
                try file.write(contentsOf: Data(rows.joined().utf8))
            }
        case .everything:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            // The checks go in one batch after the other, in place of the
            // brace that ends the rest.
            try file.write(contentsOf: encoder.encode(subject.document).dropLast() + Data(#","checks":["#.utf8))
            var separator = "\n"
            try await eachBatchOfChecks(of: subject) { checks in
                var part = Data()
                for check in checks {
                    part += Data(separator.utf8)
                    part += try encoder.encode(subject.entry(for: check))
                    separator = ",\n"
                }
                try file.write(contentsOf: part)
            }
            try file.write(contentsOf: Data("\n]}\n".utf8))
        }
        try file.close()
        _ = try FileManager.default.replaceItemAt(url, withItemAt: draft)
    }

    /// Oldest first.
    private func eachBatchOfChecks(of subject: ExportSubject, _ body: ([CheckResult]) throws -> Void) async throws {
        var last: (at: Date, id: Int64) = (subject.start, -1)
        while true {
            try Task.checkCancellation()
            let (at, id) = last
            let checks = try await dbQueue.read { db in
                try CheckResult.fetchAll(db, sql: """
                    SELECT * FROM check_results
                    WHERE target_id = ? AND (checked_at, id) > (?, ?) AND checked_at <= ?
                    ORDER BY checked_at, id LIMIT ?
                    """, arguments: [subject.target.id, at, id, subject.now, Self.exportBatchSize])
            }
            try body(checks)
            guard checks.count == Self.exportBatchSize, let final = checks.last, let finalID = final.id else { return }
            last = (final.checkedAt, finalID)
        }
    }
}

/// One domain over a range, as it is written to a file: names and times that
/// stay the same in every language, and numbers without separators.
private struct ExportSubject: Sendable {
    let target: Target
    let history: TargetHistory
    let threshold: Int
    let start: Date
    let now: Date
    let timeZone: TimeZone

    init(_ db: Database, targetId: Int64, range: HistoryRange, now: Date) throws {
        target = try Target.find(db, key: targetId)
        history = try HistoryRepository.histories(db, range: range, targetId: targetId, now: now)[targetId] ?? TargetHistory()
        threshold = try SettingsRepository.load(db).failureAlertThreshold
        start = try HistoryRepository.start(db, days: range.rawValue, now: now)
        self.now = now
        timeZone = try UptimeLedger.usedTimeZone(db).flatMap(TimeZone.init(identifier:)) ?? .current
    }

    private func time(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone))
    }

    private func time(_ secs: Int) -> String { time(Date(timeIntervalSince1970: TimeInterval(secs))) }

    /// 20261229 as 2026-12-29.
    private func date(_ day: Int) -> String {
        String(format: "%04d-%02d-%02d", day / 10_000, day / 100 % 100, day % 100)
    }

    private func result(of check: CheckResult) -> String {
        check.success ? "up" : check.errorMessage == UptimeLedger.offlineMessage ? "mac_offline" : "down"
    }

    private var incidents: [IncidentRecord] { history.incidents.reversed() }

    // MARK: - CSV

    static let checkColumns = ["domain", "time", "result", "status_code", "response_ms", "reason"]

    var daysTable: String {
        Self.table(
            header: [
                "domain", "date", "uptime_percent", "up_seconds", "down_seconds", "watched_seconds",
                "checks", "checks_while_mac_offline", "average_ms", "p95_ms",
            ],
            rows: history.days.map { day in
                let percent = RangeSummary(upSecs: day.upSecs, downSecs: day.downSecs).uptimePercent
                return [
                    target.name, date(day.day), percent.map { String(format: "%.2f", $0) } ?? "", "\(day.upSecs)", "\(day.downSecs)",
                    "\(day.upSecs + day.downSecs)", "\(day.checks)", "\(day.unreachable)",
                    day.averageMs.map(String.init) ?? "", day.p95Ms.map(String.init) ?? "",
                ]
            }
        )
    }

    var incidentsTable: String {
        Self.table(
            header: ["domain", "started", "ended", "length_seconds", "down_seconds", "failed_checks", "brief", "reason"],
            rows: incidents.map { incident in
                [
                    target.name, time(incident.startedAt), incident.endedAt.map(time) ?? "",
                    incident.endedAt.map { "\($0 - incident.startedAt)" } ?? "", "\(incident.downSecs)", "\(incident.failedChecks)",
                    incident.isConfirmed(threshold: threshold) ? "no" : "yes", incident.errorMessage ?? "",
                ]
            }
        )
    }

    func columns(of check: CheckResult) -> [String] {
        [
            target.name, time(check.checkedAt), result(of: check), check.statusCode.map(String.init) ?? "",
            check.responseTimeMs.map(String.init) ?? "", check.errorMessage ?? "",
        ]
    }

    /// Begins with the mark without which Excel misreads anything but ASCII.
    static func table(header: [String], rows: [[String]]) -> String {
        "\u{FEFF}" + ([header] + rows).map(line).joined()
    }

    static func line(_ fields: [String]) -> String {
        fields.map { field in
            guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ",") + "\n"
    }

    // MARK: - JSON

    struct Document: Encodable {
        struct Summary: Encodable {
            var uptimePercent: Double?, upSeconds: Int, downSeconds: Int, watchedPercent: Int?
            var incidents: Int, briefFailures: Int, checksWhileMacOffline: Int, averageMs: Int?
        }
        struct Day: Encodable {
            var date: String, uptimePercent: Double?, upSeconds: Int, downSeconds: Int
            var checks: Int, checksWhileMacOffline: Int, averageMs: Int?, p95Ms: Int?
        }
        struct Incident: Encodable {
            var started: String, ended: String?, downSeconds: Int, failedChecks: Int, brief: Bool, reason: String?
        }
        var name: String, address: String, from: String, to: String, timeZone: String
        var summary: Summary, days: [Day], incidents: [Incident]
    }

    struct Entry: Encodable {
        var time: String, result: String, statusCode: Int?, responseMs: Int?, reason: String?
    }

    var document: Document {
        let summary = history.summary
        let brief = history.incidents.count { !$0.isConfirmed(threshold: threshold) }
        return Document(
            name: target.name, address: target.url, from: time(start), to: time(now), timeZone: timeZone.identifier,
            summary: .init(
                uptimePercent: summary.uptimePercent, upSeconds: summary.upSecs, downSeconds: summary.downSecs,
                watchedPercent: summary.watchedPercent, incidents: history.incidents.count - brief, briefFailures: brief,
                checksWhileMacOffline: summary.unreachable, averageMs: summary.averageMs
            ),
            days: history.days.map { day in
                .init(
                    date: date(day.day), uptimePercent: RangeSummary(upSecs: day.upSecs, downSecs: day.downSecs).uptimePercent,
                    upSeconds: day.upSecs, downSeconds: day.downSecs, checks: day.checks, checksWhileMacOffline: day.unreachable,
                    averageMs: day.averageMs, p95Ms: day.p95Ms
                )
            },
            incidents: incidents.map { incident in
                .init(
                    started: time(incident.startedAt), ended: incident.endedAt.map(time), downSeconds: incident.downSecs,
                    failedChecks: incident.failedChecks, brief: !incident.isConfirmed(threshold: threshold), reason: incident.errorMessage
                )
            }
        )
    }

    func entry(for check: CheckResult) -> Entry {
        Entry(
            time: time(check.checkedAt), result: result(of: check), statusCode: check.statusCode,
            responseMs: check.responseTimeMs, reason: check.errorMessage
        )
    }
}
