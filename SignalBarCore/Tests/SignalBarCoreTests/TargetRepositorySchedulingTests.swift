import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct TargetRepositorySchedulingTests {
    private func makeRepo() throws -> TargetRepository {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        return TargetRepository(dbQueue: app.dbQueue)
    }

    @Test func dueForHTTPCheckIncludesNeverCheckedEnabledTargets() throws {
        let repo = try makeRepo()
        _ = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        #expect(try repo.dueForHTTPCheck().count == 1)
    }

    @Test func dueForHTTPCheckExcludesDisabledTargets() throws {
        let repo = try makeRepo()
        var target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        target.enabled = false
        _ = try repo.update(target)
        #expect(try repo.dueForHTTPCheck().isEmpty)
    }

    @Test func dueForHTTPCheckExcludesIndefinitelyPausedTargets() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        try repo.pause(id: target.id!, until: nil)
        #expect(try repo.dueForHTTPCheck().isEmpty)
    }

    @Test func dueForHTTPCheckExcludesPausedUntilFutureTargets() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        try repo.pause(id: target.id!, until: Date(timeIntervalSinceNow: 3600))
        #expect(try repo.dueForHTTPCheck().isEmpty)
    }

    @Test func dueForHTTPCheckExcludesRecentlyCheckedTargets() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com", checkIntervalSecs: 300))
        try repo.storeCheckResult(
            targetId: target.id!,
            outcome: HttpCheckOutcome(success: true, statusCode: 200, responseTimeMs: 10, errorMessage: nil),
            responseTimeAlertThresholdMs: 0
        )
        #expect(try repo.dueForHTTPCheck().isEmpty)
    }

    private static let offline = HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: 10, errorMessage: CheckFailure.offline.message)
    private static let refused = HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: 10, errorMessage: CheckFailure.cannotConnect.message)
    private static let answered = HttpCheckOutcome(success: true, statusCode: 200, responseTimeMs: 10, errorMessage: nil)

    /// Without the network nobody knows, so it is asked again once there is one.
    @Test func dueForHTTPCheckAsksAgainOnceTheMacIsBackOnline() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        func add(_ name: String, _ outcome: HttpCheckOutcome, secondsAgo: Int) throws {
            let id = try repo.add(NewTargetInput(name: name, url: "https://example.com/\(name.count)", checkIntervalSecs: 300)).id!
            try repo.storeCheckResult(targetId: id, outcome: outcome, responseTimeAlertThresholdMs: 0)
            try app.dbQueue.write { db in
                try db.execute(sql: "UPDATE targets SET last_checked_at = datetime('now', ?) WHERE id = ?", arguments: ["-\(secondsAgo) seconds", id])
            }
        }
        try add("Offline", Self.offline, secondsAgo: 60)
        try add("Offline just now", Self.offline, secondsAgo: 5)
        try add("Down", Self.refused, secondsAgo: 60)
        try add("Up", Self.answered, secondsAgo: 60)

        #expect(try repo.dueForHTTPCheck().isEmpty)
        #expect(try repo.dueForHTTPCheck(isBackOnline: true).map(\.name) == ["Offline"])
    }

    /// Two failures, the Mac offline for a while, then a third one: the
    /// streak goes on where it was, and an answer still ends the outage.
    @Test func aCheckWithoutANetworkLeavesTheStreaksAlone() throws {
        let repo = try makeRepo()
        let id = try repo.add(NewTargetInput(name: "A", url: "https://a.example.com")).id!
        func store(_ outcome: HttpCheckOutcome) throws -> TargetRepository.AlertTransition {
            try repo.storeCheckResult(targetId: id, outcome: outcome, responseTimeAlertThresholdMs: 0)
        }
        #expect(try store(Self.refused).newFailures == 1)
        #expect(try store(Self.offline).newFailures == 1)
        #expect(try store(Self.offline).newFailures == 1)
        #expect(try store(Self.refused).newFailures == 2)
        #expect(try repo.reportedOutage(id: id, threshold: 2)?.error == CheckFailure.cannotConnect.message)
        #expect(try store(Self.offline).newFailures == 2)
        // Unmuting now says nothing: whether it is still down is not known.
        #expect(try repo.reportedOutage(id: id, threshold: 2) == nil)
        let back = try store(Self.answered)
        #expect(back.previousFailures == 2 && back.newFailures == 0)
    }

    /// The bars of the day and the start of an outage leave those checks out.
    @Test func theDayLeavesOutChecksWithoutANetwork() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = TargetRepository(dbQueue: app.dbQueue)
        let id = try repo.add(NewTargetInput(name: "A", url: "https://a.example.com")).id!
        let now = Date(timeIntervalSince1970: 1_781_035_200)
        try app.dbQueue.write { db in
            for (minutes, message) in [(50, nil), (45, CheckFailure.offline.message), (40, CheckFailure.timedOut.message), (35, CheckFailure.timedOut.message)] {
                var check = CheckResult(targetId: id, checkedAt: now.addingTimeInterval(Double(-minutes * 60)), success: message == nil,
                                        responseTimeMs: 100, errorMessage: message)
                try check.insert(db)
            }
        }
        let slots = try #require(try repo.dayTimelines(now: now)[id]).slots
        #expect(slots.map(\.checks).reduce(0, +) == 3)
        #expect(slots.map(\.failures).reduce(0, +) == 2)
        #expect(try repo.outages(targetIds: [id])[id]?.since == now.addingTimeInterval(-40 * 60))
    }

    @Test func dueForSSLAndDomainCheckRespectTheirOwnFlags() throws {
        let repo = try makeRepo()
        _ = try repo.add(NewTargetInput(name: "SSL only", url: "https://a.com", checkSSL: true, checkDomain: false))
        _ = try repo.add(NewTargetInput(name: "Domain only", url: "https://b.com", checkSSL: false, checkDomain: true))

        #expect(try repo.dueForSSLCheck(intervalSecs: 86_400).map(\.name) == ["SSL only"])
        #expect(try repo.dueForDomainCheck(intervalSecs: 86_400).map(\.name) == ["Domain only"])
    }

    @Test func storeCheckResultTracksConsecutiveFailuresAndResetsOnSuccess() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let failing = HttpCheckOutcome(success: false, statusCode: nil, responseTimeMs: 5, errorMessage: "timeout")

        let first = try repo.storeCheckResult(targetId: target.id!, outcome: failing, responseTimeAlertThresholdMs: 0)
        #expect(first.previousFailures == 0)
        #expect(first.newFailures == 1)

        let second = try repo.storeCheckResult(targetId: target.id!, outcome: failing, responseTimeAlertThresholdMs: 0)
        #expect(second.previousFailures == 1)
        #expect(second.newFailures == 2)

        let succeeding = HttpCheckOutcome(success: true, statusCode: 200, responseTimeMs: 5, errorMessage: nil)
        let recovered = try repo.storeCheckResult(targetId: target.id!, outcome: succeeding, responseTimeAlertThresholdMs: 0)
        #expect(recovered.previousFailures == 2)
        #expect(recovered.newFailures == 0)
    }

    @Test func storeCheckResultTracksConsecutiveSlowResponses() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let slow = HttpCheckOutcome(success: true, statusCode: 200, responseTimeMs: 5000, errorMessage: nil)

        let first = try repo.storeCheckResult(targetId: target.id!, outcome: slow, responseTimeAlertThresholdMs: 1000)
        #expect(first.isSlow)
        #expect(first.newSlow == 1)

        let fast = HttpCheckOutcome(success: true, statusCode: 200, responseTimeMs: 10, errorMessage: nil)
        let recovered = try repo.storeCheckResult(targetId: target.id!, outcome: fast, responseTimeAlertThresholdMs: 1000)
        #expect(!recovered.isSlow)
        #expect(recovered.previousSlow == 1)
        #expect(recovered.newSlow == 0)
    }

    @Test func storeSSLStatusAlertsOnceBelowThresholdThenDedupesForTheDay() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let expiringSoon = Date(timeIntervalSinceNow: 3 * 86400)

        let first = try repo.storeSSLStatus(targetId: target.id!, expiryDate: expiringSoon, thresholdDays: 14)
        #expect(first.shouldAlert)
        #expect(first.daysRemaining == 3)

        let second = try repo.storeSSLStatus(targetId: target.id!, expiryDate: expiringSoon, thresholdDays: 14)
        #expect(!second.shouldAlert, "already alerted today for this target, must not alert again until tomorrow")
    }

    @Test func storeDomainStatusDoesNotAlertWhenFarFromThreshold() throws {
        let repo = try makeRepo()
        let target = try repo.add(NewTargetInput(name: "A", url: "https://a.com"))
        let farFuture = Date(timeIntervalSinceNow: 200 * 86400)

        let transition = try repo.storeDomainStatus(targetId: target.id!, expiryDate: farFuture, thresholdDays: 30)
        #expect(!transition.shouldAlert)
    }
}
