import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct TargetDetailTests {
    private let now = Date()
    private let repo: TargetRepository
    private let id: Int64

    init() throws {
        repo = TargetRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        id = try #require(try repo.add(NewTargetInput(name: "a", url: "https://a.example.com")).id)
    }

    private func check(minutesAgo: [Int], success: Bool = true, error: String? = nil) throws {
        try repo.dbQueue.write { db in
            for minutes in minutesAgo {
                var result = CheckResult(targetId: id, checkedAt: date(minutes), success: success, responseTimeMs: 100, errorMessage: error)
                try result.insert(db)
            }
        }
    }

    private func date(_ minutesAgo: Int) -> Date {
        now.addingTimeInterval(Double(-minutesAgo * 60))
    }

    private func detail(_ range: HistoryRange = .day, day: DateInterval? = nil) throws -> TargetDetail {
        while try UptimeLedger(dbQueue: repo.dbQueue).advance(timeZone: .current) > 0 {}
        return try #require(try repo.detail(targetId: id, range: range, day: day ?? DateInterval(start: date(60), end: now), now: now))
    }

    private func isSame(_ a: Date?, _ b: Date, within secs: Double = 0.01) -> Bool {
        a.map { abs($0.timeIntervalSince(b)) <= secs } ?? false
    }

    @Test func theDayIsReadWholeHoweverManyChecksCameAfterIt() throws {
        try check(minutesAgo: Array(1...3_000))
        let day = DateInterval(start: date(2_900), end: date(2_000))
        let checks = try detail(day: day).dayHistory
        // The end of a day belongs to the next one.
        #expect(checks.count == 900)
        #expect(isSame(checks.first?.checkedAt, date(2_001)))
        #expect(isSame(checks.last?.checkedAt, date(2_900)))
    }

    @Test func theLastDayHasEveryCheckOfAFrequentDomain() throws {
        try check(minutesAgo: Array(1...3_000))
        let detail = try detail()
        #expect((1_439...1_440).contains(detail.lastDay.count))
        #expect(detail.timeline?.slots.reduce(0) { $0 + $1.checks } ?? 0 >= 1_420)
        #expect(detail.history.days.isEmpty)
    }

    /// 90 days of single checks would be 130,000 rows.
    @Test func aLongerRangeReadsDaysAndNotSingleChecks() throws {
        try check(minutesAgo: Array(1...3_000))
        let detail = try detail(.week)
        #expect(detail.lastDay.isEmpty && detail.timeline == nil)
        #expect((3...4).contains(detail.history.days.count))
        #expect(detail.history.days.reduce(0) { $0 + $1.checks } == 3_000)
        #expect(detail.firstDay == detail.history.days.first?.day)
    }

    /// Down for nine days is not down for seven.
    @Test func anOutageOlderThanTheRangeKeepsItsRealStart() throws {
        try check(minutesAgo: [10 * 1_440])
        try check(minutesAgo: [9 * 1_440], success: false, error: "dns")
        try check(minutesAgo: [8 * 1_440, 6 * 1_440, 60], success: false, error: "timeout")

        let incidents = try detail(.week).history.incidents
        #expect(incidents.count == 1)
        #expect(isSame(incidents.first.map { Date(timeIntervalSince1970: Double($0.startedAt)) }, date(9 * 1_440), within: 1))
        #expect(incidents.first?.errorMessage == "dns")
        #expect(incidents.first?.endedAt == nil)
    }

    @Test func anotherDomainsChecksStayOut() throws {
        let other = try #require(try repo.add(NewTargetInput(name: "b", url: "https://b.example.com")).id)
        try repo.dbQueue.write { db in
            var result = CheckResult(targetId: other, checkedAt: date(5), success: false)
            try result.insert(db)
        }
        let mine = try detail()
        #expect(mine.history.incidents.isEmpty && mine.lastDay.isEmpty && mine.dayHistory.isEmpty)
    }
}
