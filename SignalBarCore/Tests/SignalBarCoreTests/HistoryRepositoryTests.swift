import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct HistoryRepositoryTests {
    private static let utc = TimeZone(identifier: "UTC")!
    /// 2026-06-10 00:00 UTC.
    private static let midnight = 1_781_049_600
    private static let day = 86_400
    private static let offline = "The Internet connection appears to be offline."

    private let queue: DatabaseQueue
    private let repo: HistoryRepository

    init() throws {
        queue = try AppDatabase(inMemory: DatabaseQueue()).dbQueue
        repo = HistoryRepository(dbQueue: queue)
    }

    private func addTarget(_ id: Int, interval: Int = 300, createdAt: Int = midnight - 400 * day) throws {
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO targets (id, name, url, check_interval_secs, created_at, sort_order) VALUES (?1, 'Site ' || ?1, ?2, ?3, datetime(?4, 'unixepoch'), ?1)",
                arguments: [id, "https://\(id).example.com", interval, createdAt]
            )
        }
    }

    private func insert(_ checks: [(time: Int, error: String?)], target: Int = 1, ms: Int = 100) throws {
        try queue.write { db in
            for check in checks {
                try db.execute(sql: """
                    INSERT INTO check_results (target_id, checked_at, success, response_time_ms, error_message)
                    VALUES (?, strftime('%Y-%m-%d %H:%M:%S.000', ?, 'unixepoch'), ?, ?, ?)
                    """, arguments: [target, check.time, check.error == nil, ms, check.error])
            }
        }
    }

    private func count() throws {
        while try UptimeLedger(dbQueue: queue).advance(timeZone: Self.utc) > 0 {}
    }

    private func date(_ secs: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(secs)) }

    // MARK: - Against asking every second

    /// What each second of a range says, asked one by one: the latest check
    /// before it, if that one still speaks for it.
    @Test(arguments: [HistoryRange.day, .week]) func matchesAskingEverySecond(range: HistoryRange) throws {
        let now = Self.midnight + 50_000
        let start = range == .day ? now + 1 - Self.day : Self.midnight - 6 * Self.day
        var seed: UInt64 = 42
        func random(_ range: Range<Int>) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int(seed >> 33) % range.count
        }
        var total = (up: 0, down: 0)
        for target in 1...4 {
            let interval = [60, 300, 900, 3_600][target - 1]
            try addTarget(target, interval: interval)
            var checks: [(time: Int, error: String?)] = []
            var time = start - random(0..<20_000), error: String?
            while time < now {
                checks.append((time, error))
                time += random(0..<12) == 0 ? random(1_000..<40_000) : interval + random(0..<interval)
                if random(0..<4) == 0 { error = [nil, nil, "HTTP 500", Self.offline][random(0..<4)] }
            }
            try insert(checks, target: target)
            try count()

            var up = 0, down = 0, latest = 0
            for second in start...now {
                while latest + 1 < checks.count, checks[latest + 1].time <= second { latest += 1 }
                let check = checks[latest]
                guard check.time <= second, second < check.time + 2 * interval else { continue }
                if check.error == nil { up += 1 } else if check.error != Self.offline { down += 1 }
            }
            let summary = try repo.histories(range: range, targetId: Int64(target), now: date(now))[Int64(target)]?.summary
            #expect(summary?.upSecs == up)
            #expect(summary?.downSecs == down)
            total = (total.up + up, total.down + down)
            #expect(try repo.histories(range: range, now: date(now))[Int64(target)]?.summary == summary)
        }
        #expect(total.up > 10_000 && total.down > 10_000)
    }

    // MARK: - Until now

    @Test func theLatestCheckSpeaksUntilNowButNotForLonger() throws {
        try addTarget(1)
        try insert([(Self.midnight, nil), (Self.midnight + 300, "HTTP 500")])
        try count()
        func history(_ now: Int) throws -> TargetHistory? { try repo.histories(range: .week, now: date(now))[1] }

        let soon = try history(Self.midnight + 399)
        #expect(soon?.summary.upSecs == 300)
        #expect(soon?.summary.downSecs == 100)
        #expect(soon?.incidents.first?.downSecs == 100)
        #expect(soon?.incidents.first?.endedAt == nil)
        #expect(try history(Self.midnight + 40_000)?.summary.downSecs == 600)
        #expect(try repo.histories(range: .day, now: date(Self.midnight + 399))[1]?.summary.downSecs == 100)
    }

    @Test func theFirstCheckSaysSomethingAtOnce() throws {
        try addTarget(1, createdAt: Self.midnight + 50)
        try insert([(Self.midnight + 50, nil)])
        try count()
        for range in HistoryRange.allCases {
            let summary = try repo.histories(range: range, now: date(Self.midnight + 50))[1]?.summary
            #expect(summary?.uptimePercent == 100, "\(range)")
            #expect(summary?.watchedPercent == 100, "\(range)")
        }
    }

    @Test func aNewDayAppearsBeforeItsFirstCheck() throws {
        try addTarget(1)
        try insert([(Self.midnight - 100, nil)])
        try count()
        let days = try repo.histories(range: .week, now: date(Self.midnight + 49))[1]?.days
        #expect(days?.map(\.day) == [20260609, 20260610])
        #expect(days?.map(\.upSecs) == [100, 50])
        #expect(days?.map(\.checks) == [1, 0])
    }

    // MARK: - What a range is

    @Test func aRangeOfDaysIsTheSumOfTheDaysShown() throws {
        try addTarget(1)
        try insert((0..<(40 * 24)).map { (Self.midnight - 39 * Self.day + $0 * 3_600, nil) })
        try count()
        let now = Self.midnight + Self.day - 1
        for (range, count) in [(HistoryRange.week, 7), (.month, 30), (.quarter, 40)] {
            let history = try #require(try repo.histories(range: range, now: date(now))[1])
            #expect(history.days.count == count)
            #expect(history.days.last?.day == 20260610)
            #expect(history.summary.upSecs == history.days.map(\.upSecs).reduce(0, +))
            // Ten minutes of every hour are watched.
            #expect(history.summary.watchedPercent == 16)
            #expect(history.summary.averageMs == 100)
        }
    }

    @Test func aDomainIsCountedFromWhenItWasAdded() throws {
        let added = Self.midnight - Self.day + 40_000
        try addTarget(1, createdAt: added)
        try insert(stride(from: added, to: Self.midnight + 3_600, by: 300).map { ($0, nil) })
        try count()
        let summary = try repo.histories(range: .quarter, now: date(Self.midnight + 3_599))[1]?.summary
        #expect(summary?.spanSecs == Self.day - 40_000 + 3_600)
        #expect(summary?.watchedPercent == 100)
    }

    @Test func roundsDownSoThatHundredMeansNotASecondDown() {
        #expect(RangeSummary(upSecs: 99_999, downSecs: 1).uptimePercent == 99.99)
        #expect(RangeSummary(upSecs: 100_000_000, downSecs: 1).uptimePercent == 99.99)
        #expect(RangeSummary(upSecs: 5, downSecs: 0).uptimePercent == 100)
        #expect(RangeSummary(upSecs: 0, downSecs: 5).uptimePercent == 0)
        #expect(RangeSummary().uptimePercent == nil)
        #expect(RangeSummary().watchedPercent == nil)
        #expect(RangeSummary(upSecs: 949, downSecs: 0, spanSecs: 1_000).watchedPercent == 94)
    }

    // MARK: - Incidents

    @Test func incidentsThatTouchTheRangeAreInItHoweverEarlyTheyBegan() throws {
        try addTarget(1)
        let start = Self.midnight - 6 * Self.day
        try insert([
            (start - 9_000, "old"), (start - 8_700, nil),
            (start - 600, "across"), (start - 300, "across"), (start + 1, nil),
            (Self.midnight - 600, "brief"), (Self.midnight - 300, nil), (Self.midnight, "open"),
        ])
        try count()
        let incidents = try repo.histories(range: .week, now: date(Self.midnight + 10))[1]?.incidents
        #expect(incidents?.map(\.errorMessage) == ["open", "brief", "across"])
        #expect(incidents?.map { $0.isConfirmed(threshold: 2) } == [false, false, true])
        #expect(incidents?.last?.startedAt == start - 600)
        #expect(try repo.histories(range: .day, now: date(Self.midnight + 10))[1]?.incidents.count == 2)
    }

    // MARK: - Percentiles

    @Test func percentilesAreOfAllChecksHoweverManyPartsTheyAreReadIn() async throws {
        try addTarget(1)
        let now = Self.midnight + 3_600
        for index in 0..<100 { try insert([(now - index * 70_000, nil)], ms: index + 1) }
        try insert([(now, "HTTP 500")], ms: 99_999)
        // 100 checks go back 81 days.
        #expect(try await repo.percentiles(targetId: 1, range: .quarter, now: date(now))
            == LatencyStatistics.percentiles(ofSamples: Array(1...100)))
        let week = (0..<100).filter { now - $0 * 70_000 >= Self.midnight - 6 * Self.day }.map { $0 + 1 }
        #expect(try await repo.percentiles(targetId: 1, range: .week, now: date(now)) == LatencyStatistics.percentiles(ofSamples: week))
        #expect(try await repo.percentiles(targetId: 2, range: .week, now: date(now)) == nil)
    }

    // MARK: - Cost

    /// None of what runs in the background may read the whole history: every
    /// query that touches the checks looks them up by domain or by number.
    @Test func noQueryReadsEveryCheck() throws {
        let statements = Statements()
        var configuration = Configuration()
        configuration.prepareDatabase { db in db.trace { statements.add("\($0)") } }
        let queue = try AppDatabase(inMemory: DatabaseQueue(configuration: configuration)).dbQueue
        let targets = TargetRepository(dbQueue: queue), history = HistoryRepository(dbQueue: queue)
        let id = try #require(try targets.add(NewTargetInput(name: "a", url: "https://a.example.com")).id)
        statements.clear()

        _ = try targets.currentStatus()
        _ = try targets.overview()
        for range in HistoryRange.allCases {
            _ = try history.histories(range: range)
            _ = try history.histories(range: range, targetId: id)
            _ = try history.overview(range: range)
        }
        try UptimeLedger(dbQueue: queue).advance()

        let reads = statements.all.filter { $0.contains("check_results") }
        #expect(reads.count >= 6)
        for sql in reads.map({ $0.replacing(/\?\d*/, with: "NULL") }) {
            let plan = try queue.read { try Row.fetchAll($0, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String } }
            #expect(!plan.contains { $0 == "SCAN c" || $0.hasPrefix("SCAN c ") || $0.hasPrefix("SCAN check_results") }, "\(plan) \(sql)")
        }
    }

    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [String] = []
        func add(_ sql: String) { lock.withLock { statements.append(sql) } }
        func clear() { lock.withLock { statements = [] } }
        var all: [String] { lock.withLock { statements } }
    }

    /// What the list of domains asks for: all of them, and the first day any was watched.
    @Test func overviewKnowsTheFirstDayOfAll() throws {
        #expect(try repo.overview(range: .month).firstDay == nil)
        let now = Self.midnight + 50_000
        try addTarget(1)
        try addTarget(2)
        try addTarget(3)
        try insert([(Self.midnight - 40 * Self.day, nil)], target: 1)
        try insert([(now - 600, nil), (now - 300, "HTTP 500")], target: 2)
        try count()

        let month = try repo.overview(range: .month, now: date(now))
        #expect(month.firstDay == 20_260_501)
        #expect(month.histories[2] == (try repo.histories(range: .month, targetId: 2, now: date(now))[2]))
        #expect(month.histories[2]?.summary.downSecs ?? 0 > 0)
        #expect(month.histories[3] == nil)

        // The list draws 24 hours from the checks themselves.
        let day = try repo.overview(range: .day, now: date(now))
        #expect(day.histories.isEmpty && day.firstDay == 20_260_501)
    }

    /// Only the first count of an existing database is long enough to be told about.
    @Test func progressCountsTheDaysThatAreDone() throws {
        try addTarget(1)
        let first = Self.midnight - 60 * Self.day, now = date(Self.midnight + 100)
        try insert((0..<(60 * 144)).map { (first + $0 * 600, nil) })
        #expect(try repo.overview(range: .month, now: now).building == HistoryProgress(done: 0, total: 61))

        let ledger = UptimeLedger(dbQueue: queue)
        try ledger.advance(limit: 144 * 20 + 1, timeZone: Self.utc)
        #expect(try repo.overview(range: .month, now: now).building == HistoryProgress(done: 20, total: 61))
        #expect(try TargetRepository(dbQueue: queue).detail(
            targetId: 1, range: .month, day: DateInterval(start: now, duration: 1), now: now
        )?.building == HistoryProgress(done: 20, total: 61))
        // What is left is a single step.
        try ledger.advance(limit: 1_000)
        #expect(try repo.overview(range: .month, now: now).building == nil)
        try count()
        #expect(try repo.overview(range: .month, now: now).building == nil)
    }

    @Test func tellsWhenNewChecksWereCounted() async throws {
        try addTarget(1)
        var histories = repo.observeHistories(range: .week, targetId: 1).makeAsyncIterator()
        #expect(try await histories.next()?[1] == nil)
        try insert([(Int(Date().timeIntervalSince1970) - 60, nil)])
        try count()
        var found = try await histories.next()
        while found?[1] == nil { found = try await histories.next() }
        #expect(found?[1]?.summary.uptimePercent == 100)
    }

    /// The percentiles come last, and in a table SQLite says nothing about.
    @Test(.timeLimit(.minutes(1))) func tellsWhenADayGotItsPercentiles() async throws {
        try addTarget(1)
        let yesterday = Int(Date().timeIntervalSince1970) - Self.day
        try insert([(yesterday, nil)])
        try count()
        var histories = repo.observeHistories(range: .week, targetId: 1).makeAsyncIterator()
        #expect(try await histories.next()?[1]?.days.first?.p95Ms == nil)
        try UptimeLedger(dbQueue: queue).closeDays()
        #expect(try await histories.next()?[1]?.days.first?.p95Ms == 100)
    }
}
