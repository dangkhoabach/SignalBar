import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct DayTimelineTests {
    /// 2026-03-01 12:10:00 UTC, in the middle of the 12:00 slot.
    private let now = Date(timeIntervalSince1970: 1_772_367_000)

    private func makeRepository() throws -> TargetRepository {
        TargetRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
    }

    private func addTarget(_ repo: TargetRepository, _ name: String) throws -> Int64 {
        try #require(try repo.add(NewTargetInput(name: name, url: "https://\(name).example.com")).id)
    }

    private func check(_ repo: TargetRepository, _ id: Int64, minutesAgo: Double, ms: Int? = 100, success: Bool = true) throws {
        try repo.dbQueue.write { db in
            var result = CheckResult(targetId: id, checkedAt: now.addingTimeInterval(-minutesAgo * 60), success: success, responseTimeMs: ms)
            try result.insert(db)
        }
    }

    @Test func aDayIs72SlotsOnTheClocksTwentyMinutesEndingNow() {
        let day = DayTimeline(endingAt: now)
        #expect(day.slots.count == 72)
        #expect(day.interval(ofSlot: 71).start == now.addingTimeInterval(-600))
        #expect(day.interval(ofSlot: 71).contains(now))
        #expect(day.slots.allSatisfy { $0.isEmpty })
    }

    @Test func checksLandInTheirSlotWithFailuresAndTheAverageOfTheGoodOnes() throws {
        let repo = try makeRepository()
        let id = try addTarget(repo, "a")
        try check(repo, id, minutesAgo: 1, ms: 100)
        try check(repo, id, minutesAgo: 6, ms: 200)
        try check(repo, id, minutesAgo: 9, ms: 9_000, success: false)
        try check(repo, id, minutesAgo: 25, ms: 50)

        let day = try #require(try repo.dayTimelines(now: now)[id])
        #expect(day.slots[71] == CheckSlot(checks: 3, failures: 1, averageMs: 150))
        #expect(day.slots[70] == CheckSlot(checks: 1, failures: 0, averageMs: 50))
    }

    /// An hour without checks is an empty slot, never a good one.
    @Test func timeWithoutChecksStaysEmpty() throws {
        let repo = try makeRepository()
        let id = try addTarget(repo, "a")
        try check(repo, id, minutesAgo: 1)
        try check(repo, id, minutesAgo: 180)

        let day = try #require(try repo.dayTimelines(now: now)[id])
        #expect(day.slots.filter { !$0.isEmpty }.count == 2)
        #expect(day.slots[65].isEmpty)
        #expect(day.slots[65].averageMs == nil)
    }

    @Test func aSlotOfFailuresHasNoAverage() throws {
        let repo = try makeRepository()
        let id = try addTarget(repo, "a")
        try check(repo, id, minutesAgo: 1, ms: 0, success: false)
        let day = try #require(try repo.dayTimelines(now: now)[id])
        #expect(day.slots[71] == CheckSlot(checks: 1, failures: 1, averageMs: nil))
    }

    @Test func olderChecksAndTargetsWithoutChecksAreLeftOut() throws {
        let repo = try makeRepository()
        let old = try addTarget(repo, "old")
        let new = try addTarget(repo, "new")
        let busy = try addTarget(repo, "busy")
        try check(repo, old, minutesAgo: 60 * 24 + 30)
        try check(repo, busy, minutesAgo: 5)

        let days = try repo.dayTimelines(now: now)
        #expect(days[old] == nil)
        #expect(days[new] == nil)
        #expect(days[busy] != nil)
    }

    /// The history can hold months of checks for many domains. Reading a day
    /// must go through the index by target, not over the whole table.
    @Test func theDayIsReadThroughTheIndex() throws {
        let plans = LockedStrings()
        var configuration = Configuration()
        configuration.prepareDatabase { db in db.trace { plans.append("\($0)") } }
        let repo = TargetRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue(configuration: configuration)).dbQueue)
        _ = try repo.dayTimelines(now: now)
        let sql = try #require(plans.values.last { $0.contains("AVG(CASE") })

        let plan = try repo.dbQueue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: [now, ""]).map { $0["detail"] as String }.joined(separator: "\n")
        }
        #expect(plan.contains("idx_check_results_target_time (target_id=? AND checked_at>?)"))
        #expect(!plan.contains("SCAN c"))
    }

    @Test func mergingWeighsAveragesByTheirChecks() {
        let slots = [CheckSlot(checks: 3, failures: 0, averageMs: 100), CheckSlot(checks: 2, failures: 1, averageMs: 300),
                     CheckSlot(), CheckSlot(checks: 1, failures: 1)]
        let merged = DayTimeline(start: now, slotLength: 1200, slots: slots).merged(by: 2)
        #expect(merged.slots == [CheckSlot(checks: 5, failures: 1, averageMs: 150), CheckSlot(checks: 1, failures: 1, averageMs: nil)])
        #expect(merged.slotLength == 2400)
        #expect(merged.interval(ofSlot: 1).start == now.addingTimeInterval(2400))
    }

    @Test func severalDomainsCombineSlotBySlot() {
        let a = DayTimeline(start: now, slotLength: 1200, slots: [CheckSlot(checks: 1, averageMs: 100), CheckSlot()])
        let b = DayTimeline(start: now, slotLength: 1200, slots: [CheckSlot(checks: 1, averageMs: 200), CheckSlot(checks: 1, failures: 1)])
        #expect(DayTimeline.combined([a, b])?.slots == [CheckSlot(checks: 2, averageMs: 150), CheckSlot(checks: 1, failures: 1)])
        #expect(DayTimeline.combined([]) == nil)
    }

    // MARK: - Outages

    @Test func anOutageStartsAtTheFirstFailureAfterTheLastAnswer() throws {
        let repo = try makeRepository()
        let id = try addTarget(repo, "a")
        try check(repo, id, minutesAgo: 60, success: false)
        try check(repo, id, minutesAgo: 20)
        try check(repo, id, minutesAgo: 15, success: false)
        try check(repo, id, minutesAgo: 10, success: false)

        let outage = try #require(try repo.outages(targetIds: [id])[id])
        #expect(outage.since == now.addingTimeInterval(-15 * 60))
        #expect(outage.lastAnswerAt == now.addingTimeInterval(-20 * 60))
    }

    @Test func aDomainThatNeverAnsweredHasNoLastAnswer() throws {
        let repo = try makeRepository()
        let id = try addTarget(repo, "a")
        try check(repo, id, minutesAgo: 30, success: false)
        try check(repo, id, minutesAgo: 5, success: false)

        let outage = try #require(try repo.outages(targetIds: [id])[id])
        #expect(outage == Outage(since: now.addingTimeInterval(-30 * 60), lastAnswerAt: nil))
        #expect(try repo.outages(targetIds: []).isEmpty)
    }

    // MARK: - Mute

    @Test func muteIsKeptAndChecksGoOn() throws {
        let repo = try makeRepository()
        let id = try addTarget(repo, "a")
        #expect(try repo.areAlertsMuted(id: id) == false)

        try repo.setAlertsMuted(id: id, muted: true)
        #expect(try repo.areAlertsMuted(id: id))
        #expect(try repo.list().first?.alertsMuted == true)
        #expect(try repo.dueForHTTPCheck().map(\.id) == [id])

        try repo.setAlertsMuted(id: id, muted: false)
        #expect(try repo.areAlertsMuted(id: id) == false)
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var values: [String] { lock.withLock { stored } }
    func append(_ value: String) { lock.withLock { stored.append(value) } }
}
