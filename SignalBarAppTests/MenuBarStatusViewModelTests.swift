import GRDB
import SwiftUI
import Testing
@testable import SignalBarCore
@testable import SignalBar

@MainActor
@Suite struct MenuBarStatusViewModelTests {
    private func makeRepo() throws -> TargetRepository {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        return TargetRepository(dbQueue: app.dbQueue)
    }

    // `LocalizedStringKey`'s `==` compares the format-string key plus its
    // interpolated arguments, not a rendered string - so the expected side
    // has to be built with the exact same interpolation shape as the
    // production code.
    @Test func hasDownTargetsIsFalseWithNoTargets() throws {
        let model = MenuBarStatusViewModel(targetRepo: try makeRepo())
        model.refresh()

        let up = 0, total = 0
        #expect(!model.hasDownTargets)
        // Compared through their descriptions, which spell out the key and
        // every argument: `==` on two keys holding the number 0 can come out
        // false depending on what the process has bridged before (it did once
        // the test host stopped opening the real database), while 1 or 1000
        // never do.
        let expected: LocalizedStringKey = "Domains: \(up)/\(total) up"
        #expect(String(describing: model.domainsLabel) == String(describing: expected))
    }

    @Test func hasDownTargetsIsTrueWhenATargetIsDown() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        _ = try repo.storeCheckResult(
            targetId: target.id!,
            outcome: HttpCheckOutcome(success: false, statusCode: 500, responseTimeMs: 10, errorMessage: "boom"),
            responseTimeAlertThresholdMs: 2000
        )
        let model = MenuBarStatusViewModel(targetRepo: repo)
        model.refresh()

        #expect(model.hasDownTargets)
    }

    /// The panel lists the domain that is down, by name, and not the one
    /// that is up or the one that is paused.
    @Test func listsOnlyTheDomainsThatAreDown() throws {
        let repo = try makeRepo()
        func add(_ name: String, success: Bool) throws -> Target {
            let target = try repo.add(NewTargetInput(name: name, url: "https://\(name.lowercased()).example.com"))
            _ = try repo.storeCheckResult(
                targetId: target.id!,
                outcome: HttpCheckOutcome(success: success, statusCode: success ? 200 : 500, responseTimeMs: 10, errorMessage: success ? nil : "boom"),
                responseTimeAlertThresholdMs: 2000
            )
            return target
        }
        _ = try add("Up", success: true)
        _ = try add("Down", success: false)
        let paused = try add("Paused", success: false)
        try repo.pause(id: paused.id!, until: nil)

        let model = MenuBarStatusViewModel(targetRepo: repo)
        model.refresh()

        #expect(model.downTargets.map(\.target.name) == ["Down"])
        #expect(model.hasTargets)
    }

    /// The icon and the panel agree: a domain that is paused, or not checked
    /// yet, turns neither of them red.
    @Test func aPausedOrUncheckedDomainIsNotDown() throws {
        let repo = try makeRepo()
        let paused = try repo.add(NewTargetInput(name: "Paused", url: "https://paused.example.com"))
        _ = try repo.storeCheckResult(
            targetId: paused.id!,
            outcome: HttpCheckOutcome(success: false, statusCode: 500, responseTimeMs: 10, errorMessage: "boom"),
            responseTimeAlertThresholdMs: 2000
        )
        try repo.pause(id: paused.id!, until: nil)
        _ = try repo.add(NewTargetInput(name: "New", url: "https://new.example.com"))
        let model = MenuBarStatusViewModel(targetRepo: repo)
        model.refresh()

        #expect(!model.hasDownTargets)
        #expect(model.summary.monitored == 1)
    }

    /// Nobody knows how the domains are while this Mac is offline: that turns
    /// nothing red, and doesn't count as up or as not checked yet either.
    @Test func aMacWithoutANetworkIsNotADomainThatIsDown() throws {
        let repo = try makeRepo()
        let id = try repo.add(NewTargetInput(name: "A", url: "https://a.example.com")).id!
        func check(_ failure: CheckFailure?) throws -> MenuBarStatusViewModel {
            _ = try repo.storeCheckResult(
                targetId: id,
                outcome: HttpCheckOutcome(success: failure == nil, statusCode: nil, responseTimeMs: 10, errorMessage: failure?.message),
                responseTimeAlertThresholdMs: 0
            )
            let model = MenuBarStatusViewModel(targetRepo: repo)
            model.refresh()
            return model
        }
        let offline = try check(.offline)
        #expect(offline.isMacOffline && !offline.showsWarning && offline.downTargets.isEmpty)
        #expect(offline.summary.macOffline == 1 && offline.summary.unchecked == 0 && offline.summary.up == 0)

        let down = try check(.timedOut)
        #expect(down.showsWarning && !down.isMacOffline)
        let up = try check(nil)
        #expect(!up.showsWarning && !up.isMacOffline && up.summary.up == 1)
    }
}
