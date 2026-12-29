import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct ReportGeneratorTests {
    @Test func reportsNoTargetsWhenEmpty() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let report = try ReportGenerator.generate(dbQueue: app.dbQueue, label: "Daily", days: 1)
        #expect(report.contains("No targets configured."))
    }

    @Test func includesTheFiguresOfTheHistoryAndTheExpiryDates() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        let id = try #require(try repo.add(NewTargetInput(name: "Example", url: "https://example.com")).id)
        _ = try repo.storeSSLStatus(targetId: id, expiryDate: Date(timeIntervalSinceNow: 10 * 86400), thresholdDays: 14)

        // Up for 50 minutes, down for 10, up for 40, down for one check of 5
        // and up again; then the Mac slept for as long as it had been awake.
        let now = Date()
        try app.dbQueue.write { db in
            try db.execute(sql: "UPDATE targets SET created_at = ?", arguments: [now.addingTimeInterval(-13_200)])
            for minute in stride(from: 0, through: 110, by: 5) {
                let isDown = minute == 50 || minute == 55 || minute == 100
                var check = CheckResult(
                    targetId: id, checkedAt: now.addingTimeInterval(Double(minute * 60) - 13_200), success: !isDown,
                    errorMessage: isDown ? "timeout" : nil
                )
                try check.insert(db)
            }
        }
        try UptimeLedger(dbQueue: app.dbQueue).advance()

        let report = try ReportGenerator.generate(dbQueue: app.dbQueue, label: "Weekly", days: 7, now: now)

        #expect(report.contains("SignalBar — Weekly Report (last 7 days)"))
        // 120 minutes were watched: the last check speaks for ten.
        #expect(report.contains("- Example: 87.50% uptime, 1 incident, 1 brief failure, down for 15 min, watched 54% of the time, SSL expires"), "\(report)")
    }

    /// Sent just after midnight, a weekly report still has the whole week.
    @Test func coversAllTheDaysThatAreOver() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let id = try #require(try TargetRepository(dbQueue: app.dbQueue).add(NewTargetInput(name: "Example", url: "https://example.com")).id)
        let midnight = Calendar.current.startOfDay(for: Date())
        let weekAgo = try #require(Calendar.current.date(byAdding: .day, value: -7, to: midnight))
        try app.dbQueue.write { db in
            try db.execute(sql: "UPDATE targets SET created_at = ?", arguments: [weekAgo])
            for (offset, success) in [(0.0, false), (300, false), (600, true)] {
                var check = CheckResult(targetId: id, checkedAt: weekAgo.addingTimeInterval(offset), success: success)
                try check.insert(db)
            }
        }
        try UptimeLedger(dbQueue: app.dbQueue).advance()
        let report = try ReportGenerator.generate(dbQueue: app.dbQueue, label: "Weekly", days: 7, now: midnight.addingTimeInterval(60))
        #expect(report.contains("1 incident, down for 10 min"), "\(report)")
    }

    @Test func excludesExpiryLinesWhenNoStatusStored() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        _ = try repo.add(NewTargetInput(name: "NoChecksYet", url: "https://a.com"))

        let report = try ReportGenerator.generate(dbQueue: app.dbQueue, label: "Monthly", days: 30)

        #expect(report.contains("- NoChecksYet: n/a uptime, 0 incidents"))
        #expect(!report.contains("SSL expires"))
        #expect(!report.contains("domain expires"))
    }
}
