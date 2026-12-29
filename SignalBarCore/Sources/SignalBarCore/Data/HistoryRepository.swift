import Foundation
import GRDB

/// Reads the uptime history that `UptimeLedger` keeps.
public struct HistoryRepository: Sendable {
    let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    /// Every domain over `range`, or only `targetId`.
    public func histories(range: HistoryRange, targetId: Int64? = nil, now: Date = Date()) throws -> [Int64: TargetHistory] {
        try dbQueue.read { db in try Self.histories(db, range: range, targetId: targetId, now: now) }
    }

    public func overview(range: HistoryRange, now: Date = Date()) throws -> OverviewHistory {
        try dbQueue.read { db in
            // Asked for each domain, which the key answers without a look at every day.
            let firstDay = try Int.fetchOne(db, sql: """
                SELECT MIN(first) FROM (SELECT (SELECT MIN(day) FROM uptime_days WHERE target_id = targets.id) AS first FROM targets)
                """)
            return OverviewHistory(
                histories: range == .day ? [:] : try Self.histories(db, range: range, now: now),
                firstDay: firstDay, alertThreshold: try SettingsRepository.load(db).failureAlertThreshold,
                building: try Self.progress(db, now: now)
            )
        }
    }

    /// Emits again whenever new checks were counted.
    public func observeHistories(range: HistoryRange, targetId: Int64? = nil) -> AsyncValueObservation<[Int64: TargetHistory]> {
        ValueObservation
            .tracking { db in try Self.histories(db, range: range, targetId: targetId, now: Date()) }
            .values(in: dbQueue)
    }

    /// Of the checks themselves, as far back as they are kept. Read in parts
    /// of 30 days, so no check waits for all of them.
    public func percentiles(targetId: Int64, range: HistoryRange, now: Date = Date()) async throws -> LatencyPercentiles? {
        var start = try await dbQueue.read { db in try Self.start(db, days: range.rawValue, now: now) }
        var samples: [Int] = []
        while start < now {
            let from = start, to = min(start.addingTimeInterval(30 * 86_400), now.addingTimeInterval(1))
            samples += try await dbQueue.read { db in
                try Int.fetchAll(db, sql: """
                    SELECT response_time_ms FROM check_results
                    WHERE target_id = ? AND checked_at >= datetime(?, 'unixepoch') AND checked_at < datetime(?, 'unixepoch')
                        AND success = 1 AND response_time_ms IS NOT NULL
                    """, arguments: [targetId, Int(from.timeIntervalSince1970), Int(to.timeIntervalSince1970)])
            }
            start = to
        }
        return LatencyStatistics.percentiles(ofSamples: samples)
    }

    // MARK: - Reading

    /// More checks left than one step counts happens only when the history of
    /// an existing database is made for the first time.
    static func progress(_ db: Database, now: Date) throws -> HistoryProgress? {
        let through = try UptimeLedger.through(db)
        guard let last = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM check_results"), last - through > UptimeLedger.batchSize,
              let first = try Int.fetchOne(db, sql: """
                  SELECT CAST(strftime('%s', checked_at) AS INTEGER) FROM check_results WHERE id = (SELECT MIN(id) FROM check_results)
                  """) else { return nil }
        let reached = try Int.fetchOne(db, sql: """
            SELECT CAST(strftime('%s', checked_at) AS INTEGER) FROM check_results WHERE id <= ? ORDER BY id DESC LIMIT 1
            """, arguments: [through]) ?? first
        let total = max((Int(now.timeIntervalSince1970) - first) / 86_400 + 1, 1)
        return HistoryProgress(done: min(max((reached - first) / 86_400, 0), total), total: total)
    }

    static func histories(_ db: Database, range: HistoryRange, targetId: Int64? = nil, now: Date) throws -> [Int64: TargetHistory] {
        try histories(db, days: range.rawValue, targetId: targetId, now: now)
    }

    static func histories(_ db: Database, days: Int, targetId: Int64? = nil, now: Date) throws -> [Int64: TargetHistory] {
        let start = try start(db, days: days, now: now)
        // The second that is running counts, so a first check says something at once.
        let from = Int(start.timeIntervalSince1970), until = Int(now.timeIntervalSince1970) + 1
        let zone = try UptimeLedger.usedTimeZone(db).flatMap(TimeZone.init(identifier:)) ?? .current
        var calendar = CalendarDays(timeZone: zone)

        // The time since the latest check is not in the tables yet.
        let reaches = try UptimeLedger.reaches(db)
        var tally = UptimeTally(states: try UptimeLedger.states(db), timeZone: zone)
        for id in reaches.keys where targetId == nil || id == targetId {
            tally.extend(id, until: until, reach: reaches[id] ?? 0)
        }

        var histories: [Int64: TargetHistory] = [:]
        if days == 1 {
            for (id, totals) in try lastDay(db, targetId: targetId, now: now) {
                histories[id] = TargetHistory(summary: RangeSummary(totals))
            }
        } else {
            histories = try self.days(db, from: calendar.day(of: from).key, targetId: targetId, adding: tally.days)
        }

        let incidents = try Row.fetchCursor(db, sql: """
            SELECT target_id, id, started_at, last_failed_at, ended_at, down_secs, failed_checks, error_message
            FROM incidents WHERE \(targetId == nil ? "?1 IS NULL" : "target_id = ?1") AND (ended_at IS NULL OR ended_at >= ?2)
            ORDER BY target_id, started_at DESC
            """, arguments: [targetId, from])
        while let row = try incidents.next() {
            let target: Int64 = row[0]
            var incident = IncidentRecord(
                id: row[1], startedAt: row[2], lastFailedAt: row[3], endedAt: row[4],
                downSecs: row[5], failedChecks: row[6], errorMessage: row[7]
            )
            if incident.endedAt == nil, let open = tally.states[target]?.openIncident, open.id == incident.id {
                incident.downSecs = open.downSecs
            }
            histories[target, default: TargetHistory()].incidents.append(incident)
        }

        // A domain is counted from when it was added, and from the first day
        // that is kept: before that nothing is known, not even that it was
        // not watched.
        let ages = try Row.fetchAll(db, sql: """
            SELECT id, CAST(strftime('%s', created_at) AS INTEGER), (SELECT MIN(day) FROM uptime_days WHERE target_id = targets.id)
            FROM targets WHERE \(targetId == nil ? "?1 IS NULL" : "id = ?1")
            """, arguments: [targetId])
        for row in ages {
            guard let id = row[0] as Int64?, histories[id] != nil else { continue }
            let firstDay = (row[2] as Int?).flatMap { calendar.interval(of: $0) }.map { Int($0.start.timeIntervalSince1970) }
            let since = max(from, firstDay ?? from, (row[1] as Int?) ?? from)
            histories[id]?.summary.spanSecs = max(until - since, 0)
        }
        return histories
    }

    /// Where `days` days begin: 24 hours ago for one, or the midnight that
    /// makes today the last of them.
    static func start(_ db: Database, days: Int, now: Date) throws -> Date {
        guard days > 1 else { return now.addingTimeInterval(-86_399) }
        let zone = try UptimeLedger.usedTimeZone(db).flatMap(TimeZone.init(identifier:)) ?? .current
        let calendar = CalendarDays(timeZone: zone).calendar
        return calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: now)) ?? now
    }

    private static func days(
        _ db: Database, from first: Int, targetId: Int64?, adding recent: [UptimeTally.Day: DayTotals]
    ) throws -> [Int64: TargetHistory] {
        var recent = recent
        var histories: [Int64: TargetHistory] = [:]
        var target: Int64?
        var days: [DayRecord] = []
        var sum = DayTotals()

        func add(_ day: Int, _ totals: DayTotals, p95: Int?) {
            days.append(DayRecord(
                day: day, upSecs: totals.upSecs, downSecs: totals.downSecs, checks: totals.checks,
                unreachable: totals.unreachable, averageMs: totals.averageMs, p95Ms: p95
            ))
            sum += totals
        }
        func finish() {
            guard let target else { return }
            // Past midnight, and no check of the new day yet.
            for (day, totals) in recent.filter({ $0.key.targetID == target && $0.key.key >= first }).sorted(by: { $0.key.key < $1.key.key }) {
                add(day.key, totals, p95: nil)
            }
            histories[target] = TargetHistory(summary: RangeSummary(sum), days: days)
            days = []
            sum = DayTotals()
        }

        let rows = try Row.fetchCursor(db, sql: """
            SELECT target_id, day, up_secs, down_secs, checks, failures, unreachable, ok_ms_sum, p95_ms
            FROM uptime_days WHERE \(targetId == nil ? "?1 IS NULL" : "target_id = ?1") AND day >= ?2 ORDER BY target_id, day
            """, arguments: [targetId, first])
        while let row = try rows.next() {
            let id: Int64 = row[0], day: Int = row[1]
            if id != target {
                finish()
                target = id
            }
            var totals = DayTotals(
                upSecs: row[2], downSecs: row[3], checks: row[4], failures: row[5], unreachable: row[6], okMsSum: row[7]
            )
            if let more = recent.removeValue(forKey: UptimeTally.Day(targetID: id, key: day)) { totals += more }
            add(day, totals, p95: row[8])
        }
        finish()
        return histories
    }

    /// The last 24 hours, by the same rules as the days, from the checks
    /// themselves. Joined from `targets` so each domain's day is read straight
    /// from the index, newest check first: by time alone it would read the
    /// whole history. Added up here, three times faster than in SQL.
    static func lastDay(_ db: Database, targetId: Int64? = nil, now: Date) throws -> [Int64: DayTotals] {
        let until = Int(now.timeIntervalSince1970) + 1, from = until - 86_400
        var totals: [Int64: DayTotals] = [:]
        var target: Int64?
        var next = until
        var sum = DayTotals()

        let rows = try Row.fetchCursor(db, sql: """
            SELECT t.id, 2 * t.check_interval_secs, CAST(strftime('%s', c.checked_at) AS INTEGER),
                CASE WHEN c.success THEN 1 WHEN c.error_message = ?3 THEN 2 ELSE 0 END, c.response_time_ms
            FROM targets t CROSS JOIN check_results c ON c.target_id = t.id
                AND c.checked_at >= datetime(?2 - 2 * t.check_interval_secs, 'unixepoch')
            WHERE \(targetId == nil ? "?1 IS NULL" : "t.id = ?1")
            ORDER BY t.id, c.checked_at DESC
            """, arguments: [targetId, from, UptimeLedger.offlineMessage])
        while let row = try rows.next() {
            let id: Int64 = row[0], reach: Int = row[1], time: Int = row[2]
            if id != target {
                if let target { totals[target] = sum }
                target = id
                next = until
                sum = DayTotals()
            }
            let state = CheckState(rawValue: row[3]) ?? .down
            let secs = max(min(time + reach, next) - max(time, from), 0)
            next = min(next, time)
            switch state {
            case .up: sum.upSecs += secs
            case .down: sum.downSecs += secs
            case .unreachable: break
            }
            guard time >= from else { continue }
            sum.checks += 1
            switch state {
            case .up: sum.okMsSum += (row[4] as Int?) ?? 0
            case .down: sum.failures += 1
            case .unreachable: sum.unreachable += 1
            }
        }
        if let target { totals[target] = sum }
        // Only a check from before the 24 hours, and none that reaches into them.
        return totals.filter { $0.value.checks > 0 || $0.value.upSecs + $0.value.downSecs > 0 }
    }
}

extension DayTotals {
    var averageMs: Int? {
        let succeeded = checks - failures - unreachable
        return succeeded > 0 ? okMsSum / succeeded : nil
    }
}

extension RangeSummary {
    init(_ totals: DayTotals) {
        self.init(upSecs: totals.upSecs, downSecs: totals.downSecs, unreachable: totals.unreachable, averageMs: totals.averageMs)
    }
}
