@testable import SignalBarCore
import Foundation
import GRDB
import Testing
@testable import SignalBar

@MainActor
@Suite struct TargetDetailViewModelTests {
    private func makeViewModel() throws -> (TargetDetailViewModel, TargetRepository, AppDatabase) {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        return (TargetDetailViewModel(repo: repo, historyRepo: HistoryRepository(dbQueue: app.dbQueue)), repo, app)
    }

    private func insertChecks(_ app: AppDatabase, targetId: Int64, at dates: [Date]) throws {
        try app.dbQueue.write { db in
            for date in dates {
                var result = CheckResult(targetId: targetId, checkedAt: date, success: true, statusCode: 200, responseTimeMs: 100)
                try result.insert(db)
            }
        }
    }

    /// The table reads newest-first and the chart reads left-to-right in
    /// time. A chart drawn from the raw history would run backwards without
    /// looking obviously wrong.
    @Test func theChartRunsForwardInTime() throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let now = Date()
        try insertChecks(app, targetId: target.id!, at: [now.addingTimeInterval(-7_200), now.addingTimeInterval(-3_600), now])

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        let dates = viewModel.latency.map(\.date)
        #expect(dates.count == 3 && dates == dates.sorted())
        // An hour without a check of a domain checked more often is not joined.
        #expect(Set(viewModel.latency.map(\.run)).count == 3)
    }

    @Test func nothingIsShownBeforeAnythingIsLoaded() throws {
        let (viewModel, _, _) = try makeViewModel()
        #expect(viewModel.latency.isEmpty && viewModel.cells.isEmpty && viewModel.dayHistory.isEmpty)
    }

    @Test func aLongerRangeShowsADayForEachOfItsDays() async throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let calendar = Calendar.current
        let now = Date()
        let days = [-40, -3, -2, 0].map { calendar.date(byAdding: .day, value: $0, to: now)! }
        try insertChecks(app, targetId: target.id!, at: days)
        while try UptimeLedger(dbQueue: app.dbQueue).advance(timeZone: .current) > 0 {}

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }
        #expect(viewModel.cells.isEmpty)

        viewModel.range = .month
        #expect(viewModel.cells.count == 30)
        #expect(viewModel.cells.last?.start == calendar.startOfDay(for: now))
        // Two days in a row are joined, the day after the gap is not.
        #expect(viewModel.latency.map(\.run) == [0, 0, 1])
        for _ in 0..<200 where viewModel.percentiles == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.percentiles?.sampleCount == 3)

        viewModel.range = .quarter
        #expect(viewModel.cells.count == 90)
        #expect(viewModel.latency.count == 4)
    }

    /// The day picker filters by calendar day, not by a 24-hour window from
    /// now — a check from 23:30 last night belongs to yesterday.
    @Test func historyForSelectedDayKeepsOnlyThatCalendarDay() throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        try insertChecks(app, targetId: target.id!, at: [
            today.addingTimeInterval(60),
            today.addingTimeInterval(3_600),
            yesterday.addingTimeInterval(84_600), // 23:30 yesterday
        ])

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        viewModel.selectedDay = today
        #expect(viewModel.dayHistory.count == 2)

        viewModel.selectedDay = yesterday
        #expect(viewModel.dayHistory.count == 1)
    }

    /// A domain checked every minute has 1,440 checks a day: a day before the
    /// latest 500 has to show its checks too, and so does all of today.
    @Test func aDayFurtherBackThanTheChartStillHasItsChecks() throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let now = Date()
        let threeDaysAgo = Calendar.current.date(byAdding: .day, value: -3, to: now)!
        try insertChecks(app, targetId: target.id!, at: (0..<600).map { now.addingTimeInterval(Double($0) * -0.01) })
        try insertChecks(app, targetId: target.id!, at: [threeDaysAgo])

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        viewModel.selectedDay = threeDaysAgo
        #expect(viewModel.dayHistory.count == 1)
    }

    /// Choosing a day must not end the live updates.
    @Test func aCheckMadeAfterChoosingADayAppears() async throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }
        viewModel.selectedDay = yesterday
        try insertChecks(app, targetId: target.id!, at: [yesterday])

        for _ in 0..<200 where viewModel.dayHistory.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.dayHistory.count == 1)
    }

    /// The summary beside the chart has to describe the same checks the
    /// chart draws, or the two disagree on screen.
    @Test func latencyPercentilesCoverExactlyTheChartedChecks() throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let now = Date()
        try app.dbQueue.write { db in
            for (index, ms) in [100, 200, 300, 400].enumerated() {
                var result = CheckResult(
                    targetId: target.id!, checkedAt: now.addingTimeInterval(Double(index) * -60),
                    success: true, statusCode: 200, responseTimeMs: ms
                )
                try result.insert(db)
            }
        }

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        let percentiles = try #require(viewModel.percentiles)
        #expect(percentiles.sampleCount == viewModel.latency.count)
        #expect(percentiles.p50 == 200)
        #expect(percentiles.p95 == 400)
    }

    @Test func thereAreNoPercentilesUntilSomethingHasSucceeded() throws {
        let (viewModel, repo, app) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        try app.dbQueue.write { db in
            var result = CheckResult(targetId: target.id!, success: false, responseTimeMs: 30_000)
            try result.insert(db)
        }

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        #expect(viewModel.percentiles == nil)
    }

    @Test func startPrefetchesSynchronouslySoTheFirstFrameHasData() throws {
        let (viewModel, repo, _) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))

        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        #expect(viewModel.detail?.target.id == target.id)
        #expect(viewModel.targetId == target.id)
    }

    /// Navigating from one target to another has to drop the previous
    /// target's observation; otherwise both keep writing to `detail` and the
    /// screen flickers between two targets on every scheduler write.
    @Test func startingAnotherTargetReplacesTheFirstOne() throws {
        let (viewModel, repo, _) = try makeViewModel()
        let first = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let second = try repo.add(NewTargetInput(name: "B", url: "https://b.com"))

        viewModel.start(targetId: first.id!)
        viewModel.start(targetId: second.id!)
        defer { viewModel.stop() }

        #expect(viewModel.targetId == second.id)
        #expect(viewModel.detail?.target.id == second.id)
    }

    @Test func startingATargetThatDoesNotExistLeavesNoDetail() throws {
        let (viewModel, _, _) = try makeViewModel()
        viewModel.start(targetId: 999)
        defer { viewModel.stop() }
        #expect(viewModel.detail == nil)
    }

    // MARK: - Out of the app

    /// The lines say what the page shows, in the language of the app.
    @Test func theSummaryHasTheFiguresOfThePage() async throws {
        let (viewModel, repo, app) = try makeViewModel()
        #expect(viewModel.summaryText == nil)
        let target = try repo.add(NewTargetInput(name: "Shop", url: "https://shop.example.com"))
        try insertChecks(app, targetId: target.id!, at: [Date().addingTimeInterval(-600), Date().addingTimeInterval(-300)])
        while try UptimeLedger(dbQueue: app.dbQueue).advance(timeZone: .current) > 0 {}
        viewModel.start(targetId: target.id!)
        defer { viewModel.stop() }

        let summary = try #require(viewModel.detail?.history.summary)
        let lines = try #require(viewModel.summaryText).components(separatedBy: "\n")
        #expect(lines.count == 3)
        #expect(lines[0] == "Shop (https://shop.example.com)")
        #expect(lines[1] == HistoryRange.day.spoken(summary, incidents: 0))
        #expect(lines[1].contains("100%") && lines[1].contains("\(summary.watchedPercent!)%"))
        #expect(lines[2].contains("100 ms"))
    }

    @Test func aStripSaysAllItsFigures() {
        let summary = RangeSummary(upSecs: 86_100, downSecs: 300, spanSecs: 172_800)
        let spoken = HistoryRange.month.spoken(summary, incidents: 2)
        for figure in [UptimeText.percent(99.65), UptimeText.duration(300), "2", "50%"] { #expect(spoken.contains(figure)) }
        #expect(!HistoryRange.month.spoken(RangeSummary(), incidents: 0).contains("%"))
    }

    @Test func aFileIsNamedAfterTheDomainAndItsDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        // 03:00 there, still the day before in UTC.
        let now = Date(timeIntervalSince1970: 1_781_035_200)
        #expect(HistoryExport.incidents.fileName(for: "Shop", range: .week, now: now, calendar: calendar)
            == "Shop incidents 2026-06-04 to 2026-06-10.csv")
        #expect(HistoryExport.everything.fileName(for: "a/b: c", range: .day, now: now, calendar: calendar)
            == "a-b- c history 2026-06-09 to 2026-06-10.json")
    }

    /// The page fills up while the days of an existing database are counted.
    @Test func theProgressEndsWithTheLastCheck() async throws {
        let (viewModel, repo, app) = try makeViewModel()
        let id = try #require(try repo.add(NewTargetInput(name: "A", url: "https://a.example.com")).id)
        let now = Date()
        try insertChecks(app, targetId: id, at: (0..<6_000).map { now.addingTimeInterval(Double($0 - 6_000) * 600) })
        viewModel.range = .month
        viewModel.start(targetId: id)
        defer { viewModel.stop() }
        #expect(viewModel.detail?.building?.done == 0)
        #expect(!viewModel.canExport)
        try await UptimeLedger(dbQueue: app.dbQueue).catchUp()
        for _ in 0..<300 where viewModel.detail?.building != nil || viewModel.cells.last?.upSecs == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.detail?.building == nil)
        #expect(viewModel.canExport)
        #expect(viewModel.cells.allSatisfy { $0.watchedSecs > 0 })
        // The last thing written is the p95 of the days that are over.
        for _ in 0..<300 where viewModel.latency.dropLast().contains(where: { $0.p95 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.latency.count == 30 && viewModel.latency.dropLast().allSatisfy { $0.p95 != nil })
    }
}
