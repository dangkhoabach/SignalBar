import Foundation
import GRDB
@testable import SignalBarCore
import Testing
@testable import SignalBar

@MainActor
@Suite struct OverviewViewModelTests {
    private func makeViewModel() throws -> (OverviewViewModel, TargetRepository) {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        return (OverviewViewModel(repo: repo, historyRepo: HistoryRepository(dbQueue: app.dbQueue)), repo)
    }

    /// Covers the code-review fix: row/toolbar "Delete" now only *arms* a
    /// pending confirmation instead of deleting immediately - the actual
    /// delete still has to go through `delete(id:)`.
    @Test func deleteRemovesTargetAndClearsSelection() throws {
        let (viewModel, repo) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        viewModel.selection = [target.id!]

        viewModel.delete(id: target.id!)

        #expect(try repo.list().isEmpty)
        #expect(!viewModel.selection.contains(target.id!))
    }

    @Test func deleteSelectedRemovesEveryTargetInSelection() throws {
        let (viewModel, repo) = try makeViewModel()
        let a = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let b = try repo.add(NewTargetInput(name: "B", url: "https://b.com"))
        _ = try repo.add(NewTargetInput(name: "C", url: "https://c.com"))
        viewModel.selection = [a.id!, b.id!]

        viewModel.deleteSelected()

        let remaining = try repo.list()
        #expect(remaining.count == 1)
        #expect(remaining.first?.name == "C")
        #expect(viewModel.selection.isEmpty)
    }

    @Test func aNewDomainIsCheckedAtOnce() throws {
        let (viewModel, repo) = try makeViewModel()

        viewModel.addTarget(NewTargetInput(name: "A", url: "https://a.com"))

        #expect(viewModel.checkingIds == [try #require(repo.list().first?.id)])
    }

    @Test func toggleEnabledFlipsTargetState() throws {
        let (viewModel, repo) = try makeViewModel()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        #expect(target.enabled)

        viewModel.toggleEnabled(TargetOverview(target: target, latestCheck: nil, sslStatus: nil, domainStatus: nil, uptime24hPct: nil))

        let reloaded = try repo.list().first!
        #expect(!reloaded.enabled)
    }

    @Test func muteTurnsAlertsOffForThatDomainOnly() throws {
        let (viewModel, repo) = try makeViewModel()
        let a = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        _ = try repo.add(NewTargetInput(name: "B", url: "https://b.com"))

        viewModel.setMuted(true, id: a.id!)
        #expect(try repo.list().map(\.alertsMuted) == [true, false])
        viewModel.setMuted(false, id: a.id!)
        #expect(try repo.list().map(\.alertsMuted) == [false, false])
    }

    /// A window that opens can report the page as appearing twice and then
    /// going away once. The page is still on screen, so it keeps following
    /// the database; only the last goodbye stops it.
    @Test func keepsUpdatingUntilTheLastDisappearance() async throws {
        let (viewModel, repo) = try makeViewModel()
        viewModel.start()
        viewModel.start()
        viewModel.stop()

        _ = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        for _ in 0..<100 where viewModel.overviews.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(viewModel.overviews.count == 1)

        viewModel.stop()
        _ = try repo.add(NewTargetInput(name: "B", url: "https://b.com"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(viewModel.overviews.count == 1)
    }

    // MARK: - Ranges

    private func insertChecks(_ repo: TargetRepository, targetId: Int64, daysAgo: [Int], success: Bool = true) throws {
        try repo.dbQueue.write { db in
            for days in daysAgo {
                let date = Calendar.current.date(byAdding: .day, value: -days, to: Date())!
                var result = CheckResult(targetId: targetId, checkedAt: date, success: success, responseTimeMs: success ? 100 : nil)
                try result.insert(db)
            }
        }
        while try UptimeLedger(dbQueue: repo.dbQueue).advance(timeZone: .current) > 0 {}
    }

    /// The rows go from bars to days in one step, without a blank in between.
    @Test func aLongerRangeIsShownAtOnceAndGivesTheBarsBack() throws {
        let (viewModel, repo) = try makeViewModel()
        let a = try #require(try repo.add(NewTargetInput(name: "A", url: "https://a.com")).id)
        let b = try #require(try repo.add(NewTargetInput(name: "B", url: "https://b.com")).id)
        try insertChecks(repo, targetId: a, daysAgo: [40, 2, 0])
        try insertChecks(repo, targetId: b, daysAgo: [2], success: false)
        viewModel.start()
        defer { viewModel.stop() }
        #expect(viewModel.history == nil)

        viewModel.range = .month
        let history = try #require(viewModel.history)
        #expect(history.cells.count == 30)
        #expect(history.rows[a]?.cells.count { $0.watchedSecs > 0 } == 2)
        #expect(history.rows[b]?.summary.uptimePercent == 0)
        // Two days back one was up and the other down for as long.
        #expect(history.cells[27].upSecs == history.rows[a]?.cells[27].upSecs)
        #expect(history.cells[27].downSecs == history.rows[b]?.cells[27].downSecs)
        // A single failed check is no incident.
        #expect(history.incidents == 0)

        viewModel.range = .day
        #expect(viewModel.history == nil)
        #expect(viewModel.timelines[a] != nil)
    }

    @Test func aYearIsOfferedOnceThereIsMoreThanNinetyDays() {
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 12))!
        #expect(!HistoryRange.available(firstDay: nil, selected: .day, now: now).contains(.year))
        #expect(!HistoryRange.available(firstDay: 20261001, selected: .day, now: now).contains(.year))
        #expect(HistoryRange.available(firstDay: 20260920, selected: .day, now: now).contains(.year))
        // Chosen on another page: a picker without its own value shows nothing.
        #expect(HistoryRange.available(firstDay: nil, selected: .year, now: now).contains(.year))
    }
}
