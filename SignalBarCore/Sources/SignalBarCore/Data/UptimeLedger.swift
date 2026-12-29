import Foundation
import GRDB

/// Keeps the uptime history: one row per domain and day in `uptime_days`, one
/// per outage in `incidents`, both added up from `check_results`.
///
/// It remembers the last check it counted and only ever reads on from there,
/// so adding the newest check, building the history of an existing database
/// and picking up after a crash are the same code. Results and mark are saved
/// in one transaction: no check is counted twice or left out.
///
/// The days outlive the checks they came from, and reading 90 of them takes
/// well under a millisecond where the checks would take up to seconds.
struct UptimeLedger: Sendable {
    /// Checks read per transaction. Measured with six million of them: 5 ms
    /// each, 17 at worst, so a check waiting to be saved never waits long.
    static let batchSize = 5_000
    /// Days closed per transaction, each a read of that day's checks.
    static let closingBatchSize = 4

    static let throughKey = "uptime_ledger_through_id"
    static let timeZoneKey = "uptime_ledger_timezone"

    let dbQueue: DatabaseQueue

    /// Brings the history up to date, in small steps with room for other work
    /// between them. Next to nothing when no check is new.
    func catchUp(timeZone: TimeZone = .current, now: Date = Date()) async throws {
        while try await Self.sharing({ try advance(timeZone: timeZone) }) == Self.batchSize {}
        if let used = try usedTimeZone(), used != timeZone.identifier { try await rebuildDays(in: timeZone) }
        while try await Self.sharing({ try closeDays(now: now) }) == Self.closingBatchSize {}
    }

    /// Does one step, then rests for as long as it took: a long history takes
    /// half of one core and half of the database's time, never all of it.
    private static func sharing<T>(_ step: () async throws -> T) async throws -> T {
        let start = ContinuousClock.now
        let result = try await step()
        try await Task.sleep(for: ContinuousClock.now - start)
        return result
    }

    // MARK: - New checks

    /// Counts the checks written since the last call, at most `limit` of them.
    /// Returns how many there were. `timeZone` is for a history that has not
    /// begun yet; from then on the days stay in the one it began in.
    @discardableResult
    func advance(limit: Int = batchSize, timeZone: TimeZone = .current) throws -> Int {
        try dbQueue.write { db in
            let through = try Self.through(db)
            let checks = try Self.checks(db, after: through, limit: limit)
            guard let last = checks.last else { return 0 }

            let zone: TimeZone
            if let used = try Self.usedTimeZone(db) {
                zone = TimeZone(identifier: used) ?? timeZone
            } else {
                zone = timeZone
                try AppSettingsStore.set(db, key: Self.timeZoneKey, value: timeZone.identifier)
            }
            let reaches = try Self.reaches(db)
            var tally = UptimeTally(states: try Self.states(db), timeZone: zone)
            for check in checks { tally.add(check, reach: reaches[check.targetID] ?? 0) }

            try Self.add(db, tally.days)
            for (target, incident) in tally.ended { try Self.save(db, incident, target: target) }
            for target in Set(checks.map(\.targetID)) {
                guard let state = tally.states[target] else { continue }
                let open = try state.openIncident.map { try Self.save(db, $0, target: target) }
                try db.execute(sql: """
                    INSERT INTO uptime_ledger (target_id, checked_at, state, counted_to, open_incident_id) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(target_id) DO UPDATE SET checked_at = excluded.checked_at, state = excluded.state,
                        counted_to = excluded.counted_to, open_incident_id = excluded.open_incident_id
                    """, arguments: [target, state.checkedAt, state.state.rawValue, state.countedTo, open])
            }
            try AppSettingsStore.set(db, key: Self.throughKey, value: String(last.id))
            return checks.count
        }
    }

    // MARK: - Days that are over

    /// Fills in the percentiles of days that have ended, at most `limit` a
    /// call: they need all of a day's checks, which are deleted later on.
    @discardableResult
    func closeDays(limit: Int = closingBatchSize, now: Date = Date()) throws -> Int {
        try dbQueue.write { db in
            guard let used = try Self.usedTimeZone(db), let zone = TimeZone(identifier: used) else { return 0 }
            var days = CalendarDays(timeZone: zone)
            let today = days.day(of: Int(now.timeIntervalSince1970)).key
            let ended = try Row.fetchAll(
                db, sql: "SELECT target_id, day FROM uptime_days WHERE closed = 0 AND day < ? LIMIT ?", arguments: [today, limit]
            )
            for row in ended {
                let target: Int64 = row[0], day: Int = row[1]
                var percentiles: LatencyPercentiles?
                if let interval = days.interval(of: day) {
                    let samples = try Int.fetchAll(db, sql: """
                        SELECT response_time_ms FROM check_results
                        WHERE target_id = ? AND checked_at >= datetime(?, 'unixepoch') AND checked_at < datetime(?, 'unixepoch')
                            AND success = 1 AND response_time_ms IS NOT NULL
                        """, arguments: [target, Int(interval.start.timeIntervalSince1970), Int(interval.end.timeIntervalSince1970)])
                    percentiles = LatencyStatistics.percentiles(ofSamples: samples)
                }
                try db.execute(
                    sql: "UPDATE uptime_days SET p50_ms = ?, p95_ms = ?, closed = 1 WHERE target_id = ? AND day = ?",
                    arguments: [percentiles?.p50, percentiles?.p95, target, day]
                )
            }
            // SQLite tells nobody about changes in a table without row ids.
            // Every other step also writes to one that has them.
            if !ended.isEmpty { try db.notifyChanges(in: Table("uptime_days")) }
            return ended.count
        }
    }

    // MARK: - Another time zone

    /// Cuts the days anew after this Mac moved to another time zone, for as
    /// far back as the checks are still there. Older days stay as they were,
    /// and incidents have nothing to do with midnight.
    ///
    /// Everything is added up first and swapped in at the end, so quitting
    /// halfway changes nothing.
    func rebuildDays(in timeZone: TimeZone) async throws {
        var recount = Recount(tally: UptimeTally(timeZone: timeZone))
        var isDone = false
        while !isDone {
            let soFar = recount
            (recount, isDone) = try await Self.sharing {
                try await dbQueue.read { db in
                    var next = soFar
                    let count = try next.read(db)
                    return (next, count < Self.batchSize)
                }
            }
        }

        let soFar = recount
        try await dbQueue.write { db in
            var recount = soFar
            // What was counted since the last read.
            while try recount.read(db) > 0 {}

            guard var first = recount.tally.days.keys.map(\.key).min() else { return }
            let counted = try Int.fetchOne(db, sql: "SELECT SUM(checks) FROM uptime_days") ?? 0
            if counted > recount.tally.days.values.reduce(0, { $0 + $1.checks }) {
                // Older checks were deleted, and with them maybe a part of the
                // oldest day that is left: it stays as it was.
                var days = CalendarDays(timeZone: timeZone)
                if let end = days.interval(of: first)?.end { first = days.day(of: Int(end.timeIntervalSince1970)).key }
            }

            try db.execute(sql: "DELETE FROM uptime_days WHERE day >= ?", arguments: [first])
            try Self.add(db, recount.tally.days.filter { $0.key.key >= first })
            try AppSettingsStore.set(db, key: Self.timeZoneKey, value: timeZone.identifier)
        }
    }

    /// The days added up from the start again, as far as the ledger has counted.
    private struct Recount: Sendable {
        var tally: UptimeTally
        var position: Int64 = 0

        /// Returns how many checks it read, none once it has caught up.
        mutating func read(_ db: Database) throws -> Int {
            let reaches = try UptimeLedger.reaches(db)
            let checks = try UptimeLedger.checks(db, after: position, through: UptimeLedger.through(db), limit: batchSize)
            for check in checks { tally.add(check, reach: reaches[check.targetID] ?? 0) }
            position = checks.last?.id ?? position
            return checks.count
        }
    }

    // MARK: - Reading and writing

    /// The last check that was counted.
    static func through(_ db: Database) throws -> Int64 {
        Int64(try AppSettingsStore.get(db, key: throughKey, default: "0")) ?? 0
    }

    private func usedTimeZone() throws -> String? {
        try dbQueue.read { db in try Self.usedTimeZone(db) }
    }

    static func usedTimeZone(_ db: Database) throws -> String? {
        let used = try AppSettingsStore.get(db, key: timeZoneKey, default: "")
        return used.isEmpty ? nil : used
    }

    /// In the order they were written, not by their time: that order still
    /// holds after the clock was changed.
    private static func checks(_ db: Database, after id: Int64, through last: Int64 = .max, limit: Int) throws -> [LoggedCheck] {
        var checks: [LoggedCheck] = []
        let rows = try Row.fetchCursor(db, sql: """
            SELECT id, target_id, CAST(strftime('%s', checked_at) AS INTEGER), success, response_time_ms, error_message
            FROM check_results WHERE id > ? AND id <= ? ORDER BY id LIMIT ?
            """, arguments: [id, last, limit])
        while let row = try rows.next() {
            let succeeded: Bool = row[3]
            let message: String? = succeeded ? nil : row[5]
            checks.append(LoggedCheck(
                id: row[0], targetID: row[1], time: (row[2] as Int?) ?? 0,
                state: succeeded ? .up : message == offlineMessage ? .unreachable : .down,
                responseMs: row[4], errorMessage: message
            ))
        }
        return checks
    }

    static let offlineMessage = CheckFailure.offline.message

    static func reaches(_ db: Database) throws -> [Int64: Int] {
        let rows = try Row.fetchAll(db, sql: "SELECT id, check_interval_secs FROM targets")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0] as Int64, UptimeTally.reach(intervalSecs: $0[1])) })
    }

    static func states(_ db: Database) throws -> [Int64: LedgerState] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT l.target_id, l.checked_at, l.state, l.counted_to,
                   i.id, i.started_at, i.last_failed_at, i.down_secs, i.failed_checks, i.error_message
            FROM uptime_ledger l LEFT JOIN incidents i ON i.id = l.open_incident_id
            """)
        return Dictionary(uniqueKeysWithValues: rows.map { row in
            let open = (row[4] as Int64?).map {
                IncidentRecord(id: $0, startedAt: row[5], lastFailedAt: row[6], downSecs: row[7], failedChecks: row[8], errorMessage: row[9])
            }
            return (row[0] as Int64, LedgerState(
                checkedAt: row[1], state: CheckState(rawValue: row[2]) ?? .unreachable, countedTo: row[3], openIncident: open
            ))
        })
    }

    private static func add(_ db: Database, _ days: [UptimeTally.Day: DayTotals]) throws {
        let statement = try db.cachedStatement(sql: """
            INSERT INTO uptime_days (target_id, day, up_secs, down_secs, checks, failures, unreachable, ok_ms_sum)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(target_id, day) DO UPDATE SET
                up_secs = up_secs + excluded.up_secs, down_secs = down_secs + excluded.down_secs,
                checks = checks + excluded.checks, failures = failures + excluded.failures,
                unreachable = unreachable + excluded.unreachable, ok_ms_sum = ok_ms_sum + excluded.ok_ms_sum,
                -- A check that began before midnight and was saved after it.
                closed = closed AND excluded.checks = 0
            """)
        for (day, totals) in days {
            try statement.execute(arguments: [
                day.targetID, day.key, totals.upSecs, totals.downSecs, totals.checks, totals.failures, totals.unreachable, totals.okMsSum,
            ])
        }
    }

    @discardableResult
    private static func save(_ db: Database, _ incident: IncidentRecord, target: Int64) throws -> Int64 {
        if let id = incident.id {
            try db.execute(
                sql: "UPDATE incidents SET last_failed_at = ?, ended_at = ?, down_secs = ?, failed_checks = ? WHERE id = ?",
                arguments: [incident.lastFailedAt, incident.endedAt, incident.downSecs, incident.failedChecks, id]
            )
            return id
        }
        try db.execute(sql: """
            INSERT INTO incidents (target_id, started_at, last_failed_at, ended_at, down_secs, failed_checks, error_message)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                target, incident.startedAt, incident.lastFailedAt, incident.endedAt,
                incident.downSecs, incident.failedChecks, incident.errorMessage,
            ])
        return db.lastInsertedRowID
    }
}
