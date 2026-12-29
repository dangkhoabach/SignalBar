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

    private func detail(day: DateInterval? = nil) throws -> TargetDetail {
        try #require(try repo.detail(targetId: id, day: day ?? DateInterval(start: date(60), end: now)))
    }

    private func isSame(_ a: Date?, _ b: Date) -> Bool {
        a.map { abs($0.timeIntervalSince(b)) < 0.01 } ?? false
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

    @Test func theChartCoversAFullDayOfAFrequentCheck() throws {
        try check(minutesAgo: Array(1...3_000))
        #expect((1_439...1_440).contains(try detail().history.count))
    }

    /// A Mac that slept for days, or a domain checked every hour, still has a chart.
    @Test func theChartKeepsTheLatestChecksWhenADayHasFewer() throws {
        try check(minutesAgo: (1...600).map { $0 * 60 })
        #expect(try detail().history.count == 500)
    }

    @Test func incidentsCoverSevenDaysHoweverManyChecksCameAfterThem() throws {
        try check(minutesAgo: Array(1...3_000))
        try check(minutesAgo: [3_002, 3_003], success: false, error: "timeout")
        try check(minutesAgo: [3_004])
        // Over before the seven days began.
        try check(minutesAgo: [8 * 1_440], success: false)
        try check(minutesAgo: [8 * 1_440 - 1])

        let incidents = try detail().incidents
        #expect(incidents.count == 1)
        #expect(isSame(incidents.first?.startedAt, date(3_003)))
        #expect(isSame(incidents.first?.endedAt, date(3_000)))
        #expect(incidents.first?.errorMessage == "timeout")
    }

    @Test func incidentsAreNewestFirstAndTheOngoingOneHasNoEnd() throws {
        try check(minutesAgo: [1, 2], success: false, error: "refused")
        try check(minutesAgo: [3])
        try check(minutesAgo: [4], success: false, error: "timeout")
        try check(minutesAgo: [5])

        let incidents = try detail().incidents
        #expect(incidents.map(\.errorMessage) == ["refused", "timeout"])
        #expect(isSame(incidents[0].startedAt, date(2)))
        #expect(incidents[0].endedAt == nil)
        #expect(isSame(incidents[1].endedAt, date(3)))
    }

    /// Down for nine days is not down for seven.
    @Test func anOutageOlderThanSevenDaysKeepsItsRealStart() throws {
        try check(minutesAgo: [10 * 1_440])
        try check(minutesAgo: [9 * 1_440], success: false, error: "dns")
        try check(minutesAgo: [8 * 1_440, 6 * 1_440, 60], success: false, error: "timeout")

        let incidents = try detail().incidents
        #expect(incidents.count == 1)
        #expect(isSame(incidents.first?.startedAt, date(9 * 1_440)))
        #expect(incidents.first?.errorMessage == "dns")
        #expect(incidents.first?.endedAt == nil)
    }

    /// Paused, or this Mac was off: the last thing known is that it was down.
    @Test func anOutageWithNoCheckInSevenDaysIsStillShown() throws {
        try check(minutesAgo: [10 * 1_440])
        try check(minutesAgo: [9 * 1_440], success: false)
        #expect(try detail().incidents.count == 1)
    }

    @Test func anotherDomainsChecksStayOut() throws {
        let other = try #require(try repo.add(NewTargetInput(name: "b", url: "https://b.example.com")).id)
        try repo.dbQueue.write { db in
            var result = CheckResult(targetId: other, checkedAt: date(5), success: false)
            try result.insert(db)
        }
        let mine = try detail()
        #expect(mine.incidents.isEmpty && mine.history.isEmpty && mine.dayHistory.isEmpty)
    }
}
