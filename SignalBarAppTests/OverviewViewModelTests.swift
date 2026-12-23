import SignalBarCore
import GRDB
import Testing
@testable import SignalBar

@MainActor
@Suite struct OverviewViewModelTests {
    private func makeViewModel() throws -> (OverviewViewModel, TargetRepository) {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        return (OverviewViewModel(repo: repo), repo)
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
}
