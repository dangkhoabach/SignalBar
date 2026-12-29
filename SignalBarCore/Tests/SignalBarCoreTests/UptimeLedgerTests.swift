import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct UptimeLedgerTests {
    private static let utc = TimeZone(identifier: "UTC")!
    /// 2026-06-10 00:00 UTC.
    private static let midnight = 1_781_049_600
    private static let day = 86_400

    private struct Check {
        var target: Int64
        var time: Int
        var state: CheckState
        var ms = 100
    }

    private func makeQueue(intervals: [Int]) throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        _ = try AppDatabase(inMemory: queue)
        try queue.write { db in
            for (index, interval) in intervals.enumerated() {
                try db.execute(
                    sql: "INSERT INTO targets (id, name, url, check_interval_secs) VALUES (?, ?, ?, ?)",
                    arguments: [index + 1, "Site \(index + 1)", "https://\(index + 1).example.com", interval]
                )
            }
        }
        return queue
    }

    private func insert(_ checks: [Check], into queue: DatabaseQueue) throws {
        try queue.write { db in
            let statement = try db.makeStatement(sql: """
                INSERT INTO check_results (target_id, checked_at, success, response_time_ms, error_message)
                VALUES (?, strftime('%Y-%m-%d %H:%M:%S.000', ?, 'unixepoch'), ?, ?, ?)
                """)
            for check in checks {
                let message: String? = switch check.state {
                case .up: nil
                case .down: "HTTP 500"
                case .unreachable: CheckFailure.offline.message
                }
                try statement.execute(arguments: [check.target, check.time, check.state == .up, check.ms, message])
            }
        }
    }

    private func run(_ queue: DatabaseQueue, _ sql: String) throws {
        try queue.write { try $0.execute(sql: sql) }
    }

    private func number(_ queue: DatabaseQueue, _ sql: String) throws -> Int? {
        try queue.read { try Int.fetchOne($0, sql: sql) }
    }

    /// Everything the ledger keeps, incident numbers aside: those depend on
    /// the order in which outages were saved.
    private func contents(_ queue: DatabaseQueue) throws -> [[String]] {
        try queue.read { db in
            try [
                "SELECT target_id, day, up_secs, down_secs, checks, failures, unreachable, ok_ms_sum FROM uptime_days ORDER BY 1, 2",
                """
                SELECT target_id, started_at, last_failed_at, ended_at, down_secs, failed_checks, error_message
                FROM incidents ORDER BY 1, 2, 3, 4, 6
                """,
                """
                SELECT l.target_id, l.checked_at, l.state, l.counted_to, i.started_at, i.failed_checks
                FROM uptime_ledger l LEFT JOIN incidents i ON i.id = l.open_incident_id ORDER BY 1
                """,
                "SELECT value FROM app_settings WHERE key = 'uptime_ledger_through_id'",
            ].map { sql in try Row.fetchAll(db, sql: sql).map { $0.databaseValues.map(\.description).joined(separator: "|") } }
        }
    }

    // MARK: - Against SQL

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Everything that happens to a list of checks: late ones, nights asleep,
    /// checks by hand, two in a second, a lost connection, a clock set back.
    private func randomChecks(targets: Int, each: Int, from start: Int, intervals: [Int], using random: inout Generator) -> [Check] {
        var clocks = (0..<targets).map { _ in start + Int.random(in: 0..<Self.day, using: &random) }
        var states = [CheckState](repeating: .up, count: targets)
        var checks: [Check] = []
        for _ in 0..<(targets * each) {
            let index = Int.random(in: 0..<targets, using: &random)
            switch Int.random(in: 0..<100, using: &random) {
            case 0..<60: clocks[index] += intervals[index] + Int.random(in: 0..<40, using: &random)
            case 60..<72: clocks[index] += intervals[index] * Int.random(in: 1...3, using: &random)
            case 72..<80: clocks[index] += Int.random(in: 1..<60, using: &random)
            case 80..<84: break
            case 84..<96: clocks[index] += Int.random(in: 3_600..<(2 * Self.day), using: &random)
            default: clocks[index] -= Int.random(in: 1..<10_000, using: &random)
            }
            if Int.random(in: 0..<3, using: &random) == 0 {
                states[index] = [.up, .up, .down, .down, .unreachable].randomElement(using: &random)!
            }
            checks.append(Check(
                target: Int64(index + 1), time: clocks[index], state: states[index], ms: Int.random(in: 1..<2_000, using: &random)
            ))
        }
        return checks
    }

    /// 2,000 domains in four time zones, their days and outages worked out a
    /// second time by queries that share nothing with the ledger. The start
    /// dates put the change of the clocks into the range.
    @Test(arguments: [
        ("UTC", 1_781_049_600), ("Asia/Ho_Chi_Minh", 1_781_049_600),
        ("America/New_York", 1_772_600_000), ("Australia/Lord_Howe", 1_775_000_000),
    ])
    func matchesAnIndependentQuery(zone: String, start: Int) throws {
        var random = Generator(state: UInt64(start) ^ UInt64(zone.count))
        let timeZone = TimeZone(identifier: zone)!
        let intervals = (0..<500).map { _ in [30, 60, 300, 900, 3_600].randomElement(using: &random)! }
        let queue = try makeQueue(intervals: intervals)
        try insert(randomChecks(targets: 500, each: 40, from: start, intervals: intervals, using: &random), into: queue)
        let ledger = UptimeLedger(dbQueue: queue)
        while try ledger.advance(limit: 3_333, timeZone: timeZone) > 0 {}

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        try queue.write { db in
            try db.execute(sql: "CREATE TEMP TABLE days (key INTEGER PRIMARY KEY, a INTEGER, b INTEGER)")
            var date = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(start - 30 * Self.day)))
            for _ in 0..<200 {
                let next = calendar.startOfDay(for: date.addingTimeInterval(36 * 3_600))
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                try db.execute(sql: "INSERT INTO days VALUES (?, ?, ?)", arguments: [
                    parts.year! * 10_000 + parts.month! * 100 + parts.day!, Int(date.timeIntervalSince1970), Int(next.timeIntervalSince1970),
                ])
                date = next
            }
            try db.execute(sql: """
                CREATE TEMP TABLE spans AS
                WITH checks AS (
                    SELECT c.id, c.target_id, CAST(strftime('%s', c.checked_at) AS INTEGER) t, 2 * t.check_interval_secs reach,
                        CASE WHEN c.success = 1 THEN 1 WHEN c.error_message = 'The Internet connection appears to be offline.' THEN 2 ELSE 0 END s,
                        c.response_time_ms ms
                    FROM check_results c JOIN targets t ON t.id = c.target_id
                )
                SELECT id, target_id, t, s, ms, MAX(t) OVER before a,
                    MIN(t + reach, LEAD(t) OVER (PARTITION BY target_id ORDER BY id)) b
                FROM checks WINDOW before AS (PARTITION BY target_id ORDER BY id ROWS UNBOUNDED PRECEDING);
                CREATE INDEX spans_id ON spans(id);
                """)
        }

        let wrongDays = try queue.read { db in
            try Row.fetchAll(db, sql: """
                WITH seconds AS (
                    SELECT target_id, key day, SUM((s = 1) * (MIN(p.b, d.b) - MAX(p.a, d.a))) up, SUM((s = 0) * (MIN(p.b, d.b) - MAX(p.a, d.a))) down
                    FROM spans p JOIN days d ON d.a < p.b AND d.b > p.a WHERE s <> 2 AND p.b > p.a GROUP BY 1, 2
                ), counts AS (
                    SELECT target_id, key day, COUNT(*) n, SUM(s = 0) f, SUM(s = 2) u, SUM(CASE WHEN s = 1 THEN ms ELSE 0 END) ms
                    FROM spans p JOIN days d ON p.t >= d.a AND p.t < d.b GROUP BY 1, 2
                ), expected AS (
                    SELECT target_id, day, IFNULL(up, 0), IFNULL(down, 0), IFNULL(n, 0), IFNULL(f, 0), IFNULL(u, 0), IFNULL(ms, 0)
                    FROM seconds FULL JOIN counts USING (target_id, day)
                ), kept AS (SELECT target_id, day, up_secs, down_secs, checks, failures, unreachable, ok_ms_sum FROM uptime_days)
                SELECT * FROM (SELECT * FROM expected EXCEPT SELECT * FROM kept)
                UNION ALL SELECT * FROM (SELECT * FROM kept EXCEPT SELECT * FROM expected)
                """)
        }
        #expect(wrongDays.isEmpty, "\(wrongDays.prefix(3))")

        let wrongIncidents = try queue.read { db in
            try Row.fetchAll(db, sql: """
                WITH telling AS (SELECT *, LAG(s) OVER (PARTITION BY target_id ORDER BY id) previous FROM spans WHERE s <> 2),
                numbered AS (SELECT *, SUM(s = 0 AND previous IS NOT 0) OVER (PARTITION BY target_id ORDER BY id) n FROM telling),
                grouped AS (
                    SELECT target_id, MIN(CASE WHEN s = 0 THEN id END) first, MAX(CASE WHEN s = 0 THEN id END) last,
                        MIN(CASE WHEN s = 1 THEN id END) recovery,
                        SUM(CASE WHEN s = 0 THEN MAX(0, IFNULL(b, a) - a) ELSE 0 END) secs, SUM(s = 0) failed
                    FROM numbered WHERE n > 0 GROUP BY target_id, n
                ), found AS (
                    SELECT target_id, (SELECT t FROM spans WHERE id = first), (SELECT t FROM spans WHERE id = last),
                        (SELECT t FROM spans WHERE id = recovery), secs, failed
                    FROM grouped
                ),
                kept AS (SELECT target_id, started_at, last_failed_at, ended_at, down_secs, failed_checks FROM incidents)
                SELECT * FROM (SELECT * FROM found EXCEPT SELECT * FROM kept)
                UNION ALL SELECT * FROM (SELECT * FROM kept EXCEPT SELECT * FROM found)
                UNION ALL SELECT COUNT(*), 0, 0, 0, 0, 0 FROM found HAVING COUNT(*) <> (SELECT COUNT(*) FROM kept)
                """)
        }
        #expect(wrongIncidents.isEmpty, "\(wrongIncidents.prefix(3))")

        // No day holds more than itself, and there was something to compare.
        let impossible = try queue.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM uptime_days u JOIN days d ON d.key = u.day
                WHERE up_secs < 0 OR down_secs < 0 OR up_secs + down_secs > d.b - d.a
                """)
        }
        #expect(impossible == 0)
        let sizes = try contents(queue).map(\.count)
        #expect(sizes[0] > 1_500 && sizes[1] > 1_000, "\(sizes)")
    }

    // MARK: - Once each

    private func smallHistory() -> (intervals: [Int], checks: [Check]) {
        var random = Generator(state: 7)
        let intervals = (0..<12).map { _ in [60, 300].randomElement(using: &random)! }
        return (intervals, randomChecks(targets: 12, each: 50, from: Self.midnight, intervals: intervals, using: &random))
    }

    @Test(arguments: [1, 7, 100]) func theSizeOfABatchChangesNothing(limit: Int) throws {
        let (intervals, checks) = smallHistory()
        let whole = try makeQueue(intervals: intervals), parts = try makeQueue(intervals: intervals)
        try insert(checks, into: whole)
        try insert(checks, into: parts)
        #expect(try UptimeLedger(dbQueue: whole).advance(timeZone: Self.utc) == checks.count)
        // A new ledger each time, as after quitting between two batches.
        while try UptimeLedger(dbQueue: parts).advance(limit: limit, timeZone: Self.utc) > 0 {}
        #expect(try contents(parts) == contents(whole))
    }

    @Test func countingAsTheChecksArriveEqualsCountingThemLater() throws {
        let (intervals, checks) = smallHistory()
        let later = try makeQueue(intervals: intervals), live = try makeQueue(intervals: intervals)
        try insert(checks, into: later)
        try UptimeLedger(dbQueue: later).advance(timeZone: Self.utc)
        for check in checks {
            try insert([check], into: live)
            try UptimeLedger(dbQueue: live).advance(timeZone: Self.utc)
        }
        #expect(try contents(live) == contents(later))
    }

    @Test func aBatchThatFailsLeavesNothingBehind() throws {
        let (intervals, checks) = smallHistory()
        let queue = try makeQueue(intervals: intervals), whole = try makeQueue(intervals: intervals)
        try insert(checks, into: queue)
        try insert(checks, into: whole)
        try UptimeLedger(dbQueue: whole).advance(timeZone: Self.utc)

        let ledger = UptimeLedger(dbQueue: queue)
        try ledger.advance(limit: 200, timeZone: Self.utc)
        let before = try contents(queue)
        try run(queue, "CREATE TRIGGER fail BEFORE UPDATE ON uptime_ledger BEGIN SELECT RAISE(ABORT, 'no'); END")
        #expect(throws: DatabaseError.self) { try ledger.advance(timeZone: Self.utc) }
        #expect(try contents(queue) == before)

        try run(queue, "DROP TRIGGER fail")
        try ledger.advance(timeZone: Self.utc)
        #expect(try contents(queue) == contents(whole))
    }

    /// The interval in force when a check is counted sets how long it speaks for.
    @Test func aNewIntervalAppliesFromThenOn() throws {
        let queue = try makeQueue(intervals: [300])
        let ledger = UptimeLedger(dbQueue: queue)
        try insert([Check(target: 1, time: Self.midnight, state: .up), Check(target: 1, time: Self.midnight + 3_600, state: .up)], into: queue)
        try ledger.advance(timeZone: Self.utc)
        try run(queue, "UPDATE targets SET check_interval_secs = 1800")
        try insert([Check(target: 1, time: Self.midnight + 7_200, state: .up)], into: queue)
        try ledger.advance(timeZone: Self.utc)
        #expect(try number(queue, "SELECT up_secs FROM uptime_days") == 600 + 3_600)
    }

    // MARK: - Days that are over

    @Test func aDayGetsItsPercentilesOnceItIsOver() async throws {
        let queue = try makeQueue(intervals: [300])
        let ledger = UptimeLedger(dbQueue: queue)
        // Exactly midnight belongs to the new day.
        let times = (0..<100).map { Self.midnight + $0 * 300 } + [Self.midnight + Self.day]
        try insert(times.enumerated().map { Check(target: 1, time: $1, state: .up, ms: $0 + 1) }, into: queue)
        func row(_ day: Int) throws -> [Int?] {
            let row = try queue.read { try Row.fetchOne($0, sql: "SELECT p50_ms, p95_ms, closed FROM uptime_days WHERE day = ?", arguments: [day]) }
            return [row?[0], row?[1], row?[2]]
        }

        try await ledger.catchUp(timeZone: Self.utc, now: Date(timeIntervalSince1970: TimeInterval(Self.midnight + Self.day - 1)))
        #expect(try row(20260610) == [nil, nil, 0])
        let nextDay = Date(timeIntervalSince1970: TimeInterval(Self.midnight + Self.day + 60))
        try await ledger.catchUp(timeZone: Self.utc, now: nextDay)
        let expected = LatencyStatistics.percentiles(ofSamples: Array(1...100))
        #expect(try row(20260610) == [expected?.p50, expected?.p95, 1])
        #expect(try row(20260611) == [nil, nil, 0])

        // Began before midnight, saved after the day was closed.
        try insert((0..<100).map { _ in Check(target: 1, time: Self.midnight + Self.day - 1, state: .up, ms: 9_000) }, into: queue)
        try await ledger.catchUp(timeZone: Self.utc, now: nextDay)
        #expect(try row(20260610)[1] == 9_000)
        #expect(try row(20260610)[2] == 1)
    }

    // MARK: - Another time zone

    @Test func movingToAnotherTimeZoneCutsTheDaysAnew() async throws {
        let (intervals, checks) = smallHistory()
        let hanoi = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        let moved = try makeQueue(intervals: intervals), native = try makeQueue(intervals: intervals)
        try insert(checks, into: moved)
        try insert(checks, into: native)
        try await UptimeLedger(dbQueue: native).catchUp(timeZone: hanoi)

        let ledger = UptimeLedger(dbQueue: moved)
        try await ledger.catchUp(timeZone: Self.utc)
        let sum = "SELECT SUM(up_secs) + 1000 * SUM(down_secs) + 1000000 * SUM(checks) FROM uptime_days"
        let before = try number(moved, sum)
        #expect(try contents(moved)[0] != contents(native)[0])
        try await ledger.catchUp(timeZone: hanoi)
        #expect(try contents(moved) == contents(native))
        #expect(try number(moved, sum) == before)
        #expect(try number(moved, "SELECT COUNT(*) FROM uptime_days WHERE closed = 0") == 0)
    }

    @Test func daysWhoseChecksAreGoneStayAsTheyWere() async throws {
        let queue = try makeQueue(intervals: [300])
        let ledger = UptimeLedger(dbQueue: queue)
        try insert((0..<(4 * 288)).map { Check(target: 1, time: Self.midnight + $0 * 300, state: .up) }, into: queue)
        try await ledger.catchUp(timeZone: Self.utc)
        // The first day and half of the second are deleted.
        try run(queue, "DELETE FROM check_results WHERE id <= 432")
        func days() throws -> [Int: Int] {
            try queue.read { db in
                Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT day, checks FROM uptime_days").map { ($0[0], $0[1]) })
            }
        }
        try await ledger.catchUp(timeZone: TimeZone(identifier: "Asia/Ho_Chi_Minh")!)
        let result = try days()
        #expect(result[20260610] == 288)
        #expect(result[20260611] == 288)
        #expect(result[20260612] == 288)
        // 84 checks from 17:00 to midnight UTC fall on the 14th over there.
        #expect(result[20260614] == 84)
    }

    // MARK: - Deleting

    @Test func aCheckThatWasNotCountedYetIsNotDeleted() throws {
        let queue = try makeQueue(intervals: [300])
        let old = Int(Date().timeIntervalSince1970) - 200 * Self.day
        try insert((0..<10).map { Check(target: 1, time: old + $0 * 300, state: .up) }, into: queue)
        try UptimeLedger(dbQueue: queue).advance(limit: 4, timeZone: Self.utc)
        try SchedulerStateStore(dbQueue: queue).cleanupHistoryIfDue(retentionDays: 90, summaryDays: 0)
        #expect(try queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM check_results ORDER BY id") } == Array(5...10))
        // The day it belongs to stays: summaries are kept forever here.
        #expect(try contents(queue)[0].count == 1)
    }

    @Test func summariesAreDeletedAfterTheirOwnTime() throws {
        let queue = try makeQueue(intervals: [300])
        let now = Int(Date().timeIntervalSince1970)
        try insert([500, 300, 10].flatMap { ago in [
            Check(target: 1, time: now - ago * Self.day, state: .down), Check(target: 1, time: now - ago * Self.day + 1, state: .up),
        ] } + [Check(target: 1, time: now, state: .down)], into: queue)
        try UptimeLedger(dbQueue: queue).advance(timeZone: .current)
        try SchedulerStateStore(dbQueue: queue).cleanupHistoryIfDue(retentionDays: 0, summaryDays: 400)
        #expect(try contents(queue)[1].count == 3)
        #expect(try number(queue, "SELECT COUNT(*) FROM check_results") == 7)
        let oldest = try number(queue, "SELECT MIN(started_at) FROM incidents")
        #expect(oldest == now - 300 * Self.day)
    }

    @Test func deletingADomainDeletesItsHistory() throws {
        let (intervals, checks) = smallHistory()
        let queue = try makeQueue(intervals: intervals)
        try insert(checks, into: queue)
        try UptimeLedger(dbQueue: queue).advance(timeZone: Self.utc)
        try run(queue, "DELETE FROM targets WHERE id <> 3")
        for table in ["uptime_days", "incidents", "uptime_ledger"] {
            #expect(try queue.read { try Int.fetchAll($0, sql: "SELECT DISTINCT target_id FROM \(table)") } == [3])
        }
    }
}
