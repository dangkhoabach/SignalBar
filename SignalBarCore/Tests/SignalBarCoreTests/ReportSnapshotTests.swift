import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct ReportSnapshotTests {
    /// Noon, so that hours back stay on the same day.
    private let now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!

    private func add(_ name: String, to app: AppDatabase, since start: Date) throws -> Int64 {
        let id = try #require(try TargetRepository(dbQueue: app.dbQueue).add(NewTargetInput(name: name, url: "https://\(UUID().uuidString).example.com")).id)
        try app.dbQueue.write { db in try db.execute(sql: "UPDATE targets SET created_at = ? WHERE id = ?", arguments: [start, id]) }
        return id
    }

    /// A check every five minutes from `start` until now, failing in `down`.
    private func check(_ id: Int64, in app: AppDatabase, from start: Date, down: [Range<Int>] = []) throws {
        let minutes = Int(now.timeIntervalSince(start) / 60)
        try app.dbQueue.write { db in
            for minute in stride(from: 0, through: minutes, by: 5) {
                let fails = down.contains { $0.contains(minute) }
                var check = CheckResult(
                    targetId: id, checkedAt: start.addingTimeInterval(Double(minute * 60)), success: !fails,
                    errorMessage: fails ? "timeout" : nil
                )
                try check.insert(db)
            }
        }
    }

    private func snapshot(_ app: AppDatabase, days: Int = 7) throws -> ReportSnapshot {
        try UptimeLedger(dbQueue: app.dbQueue).advance()
        return try ReportSnapshot.read(dbQueue: app.dbQueue, label: "Weekly", days: days, now: now)
    }

    @Test func nothingIsReportedWithoutDomains() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let report = try snapshot(app)
        #expect(report.domains.isEmpty && report.outages.isEmpty && report.expiries.isEmpty)
        #expect(report.total.uptimePercent == nil)
        #expect(report.dayShares == Array(repeating: nil, count: 8))
    }

    /// What goes down together is one outage; what goes down later is another.
    @Test func incidentsThatBeginTogetherAreOneOutage() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let start = now.addingTimeInterval(-10 * 3_600)
        for (name, down) in [("C", [60..<90]), ("A", [65..<125]), ("B", [60..<90, 200..<215])] {
            try check(try add(name, to: app, since: start), in: app, from: start, down: down)
        }
        let report = try snapshot(app)
        #expect(report.outages.map(\.names) == [["B"], ["A", "B", "C"]])
        #expect(report.outages.map(\.downSecs) == [900, 3_600])
        #expect(report.outages.allSatisfy { !$0.isOngoing })
        #expect(report.domains.map(\.name) == ["A", "B", "C"])
        #expect(report.domains.map(\.incidents) == [1, 2, 1])
        #expect(report.up == 3 && report.down == 0 && report.monitored == 3)
        let down = report.domains.map(\.summary.downSecs).reduce(0, +)
        #expect(report.total.downSecs == down)
    }

    /// A hiccup of the line fails a check of every domain: once, not many times.
    @Test func briefFailuresAtOnceAreCountedOnce() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let start = now.addingTimeInterval(-10 * 3_600)
        for name in ["A", "B", "C"] {
            try check(try add(name, to: app, since: start), in: app, from: start, down: name == "B" ? [100..<105, 300..<305] : [100..<105])
        }
        let report = try snapshot(app)
        #expect(report.briefFailures == 2 && report.outages.isEmpty)
        #expect(report.domains.map(\.briefFailures) == [2, 1, 1])
    }

    @Test func anOutageThatGoesOnIsFirst() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let start = now.addingTimeInterval(-10 * 3_600)
        try check(try add("Down", to: app, since: start), in: app, from: start, down: [300..<10_000])
        try check(try add("Back", to: app, since: start), in: app, from: start, down: [400..<430])
        let report = try snapshot(app)
        #expect(report.outages.map(\.names) == [["Down"], ["Back"]])
        #expect(report.outages.map(\.isOngoing) == [true, false])
        #expect(report.down == 1 && report.up == 1)
        #expect(report.domains.first?.name == "Down")
    }

    /// Nobody watches a paused domain, so nobody knows whether it still is down.
    @Test func aPausedDomainIsNeitherUpNorStillDown() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let start = now.addingTimeInterval(-3_600)
        let id = try add("Paused", to: app, since: start)
        try check(id, in: app, from: start, down: [30..<1_000])
        try app.dbQueue.write { db in try db.execute(sql: "UPDATE targets SET enabled = 0 WHERE id = ?", arguments: [id]) }
        let report = try snapshot(app)
        #expect(report.monitored == 0 && report.down == 0)
        #expect(report.outages.map(\.isOngoing) == [false])
    }

    /// Red in the strip is an incident: a brief failure leaves no mark, and a
    /// day without a check is no good day.
    @Test func eachDayHasTheShareOfItsWorstDomain() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let yesterday = now.addingTimeInterval(-86_400), start = Calendar.current.startOfDay(for: yesterday)
        try check(try add("Brief", to: app, since: start), in: app, from: start, down: [60..<65])
        try check(try add("Half", to: app, since: start), in: app, from: start, down: [0..<720])
        let shares = try snapshot(app).dayShares
        #expect(shares.count == 8)
        #expect(shares.prefix(6).allSatisfy { $0 == nil })
        let half = try #require(shares[6])
        // The days on which the clocks change have an hour more or less.
        #expect(abs(half - 0.5) < 0.03)
        #expect(shares[7] == 0)
    }

    @Test func expiriesOfOneDayAreTogetherAndSoonestFirst() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        let ids = try ["A", "B", "C"].map { try add($0, to: app, since: now) }
        for (id, days) in zip(ids, [40, 40, 5]) {
            _ = try repo.storeSSLStatus(targetId: id, expiryDate: now.addingTimeInterval(Double(days) * 86_400), thresholdDays: 14)
        }
        _ = try repo.storeDomainStatus(targetId: ids[0], expiryDate: now.addingTimeInterval(-2 * 86_400), thresholdDays: 30)
        let expiries = try snapshot(app).expiries
        #expect(expiries.map(\.names) == [["A"], ["C"], ["A", "B"]])
        #expect(expiries.map(\.kind) == [.domain, .ssl, .ssl])
        #expect(expiries.map(\.daysLeft) == [-2, 5, 40])
        #expect(expiries.map(\.isSoon) == [true, true, false])
    }
}
