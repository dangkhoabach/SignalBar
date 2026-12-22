import Foundation
import Testing
@testable import SignalBarCore
@testable import SignalBar

@Suite struct DomainSummaryTests {
    private let now = Date(timeIntervalSince1970: 1_772_367_000)

    private func overview(_ id: Int64, success: Bool?, ms: Int = 100, secondsAgo: Double = 30, change: (inout Target) -> Void = { _ in }) -> TargetOverview {
        var target = Target(id: id, name: "T\(id)", url: "https://t\(id).example.com")
        change(&target)
        let check = success.map {
            CheckResult(targetId: id, checkedAt: now.addingTimeInterval(-secondsAgo), success: $0, responseTimeMs: ms)
        }
        return TargetOverview(target: target, latestCheck: check, sslStatus: nil, domainStatus: nil, uptime24hPct: nil)
    }

    @Test func countsOnlyTheDomainsBeingWatched() {
        let summary = DomainSummary([
            overview(1, success: true, ms: 50, secondsAgo: 90),
            overview(2, success: true, ms: 150),
            overview(3, success: false, ms: 9_000),
            overview(4, success: nil),
            overview(5, success: false) { $0.pausedIndefinitely = true },
            overview(6, success: true) { $0.enabled = false },
        ], now: now)
        #expect(summary.up == 2)
        #expect(summary.monitored == 4)
        #expect(summary.down.map(\.id) == [3])
        #expect(summary.unchecked == 1) // so the panel does not say that all are up
        #expect(summary.averageMs == 100) // the failed check's time is not a response time
        #expect(summary.lastCheckedAt == now.addingTimeInterval(-30))
    }

    @Test func aMutedDomainThatIsDownStillCountsAsDown() {
        let summary = DomainSummary([overview(1, success: false) { $0.alertsMuted = true }], now: now)
        #expect(summary.down.count == 1)
    }

    @Test func nothingWatchedHasNoAverageAndNoTime() {
        #expect(DomainSummary([], now: now) == DomainSummary())
        #expect(DomainSummary([], now: now).averageMs == nil)
    }

    @Test func durationsNameAtMostTwoUnits() {
        let english = Locale(identifier: "en_US")
        func text(_ seconds: Double) -> String? {
            DomainSummary.duration(since: now.addingTimeInterval(-seconds), now: now, locale: english)
        }
        #expect(text(59) == nil)
        #expect(text(14 * 60 + 20) == "14 minutes")
        #expect(text(3 * 3600 + 5 * 60) == "3 hours, 5 minutes")
        #expect(text(2 * 86_400 + 4 * 3600 + 300) == "2 days, 4 hours")
        let vietnamese = DomainSummary.duration(since: now.addingTimeInterval(-840), now: now, locale: Locale(identifier: "vi"))
        #expect(vietnamese == "14 phút")
    }
}

@Suite struct CheckDrawingTests {
    @Test func barsGrowWithTheResponseTimeAndStayInRange() {
        let heights = [0.0, 10, 40, 200, 1000, 3000, 60_000].map(LatencyScale.fraction)
        #expect(heights == heights.sorted())
        #expect(heights.first == 0.12)
        #expect(heights.last == 1)
    }

    @Test func aFailureIsFullHeight() {
        #expect(CheckBars.height(of: CheckSlot(checks: 4, failures: 1, averageMs: 20)) == 1)
        #expect(CheckBars.height(of: CheckSlot(checks: 4, failures: 0, averageMs: 20)) < 0.5)
    }

    @Test func narrowRowsMergeSlotsEvenly() {
        #expect(CheckBars.mergeFactor(width: 560) == 1)
        #expect(CheckBars.mergeFactor(width: 250) == 2)
        #expect(CheckBars.mergeFactor(width: 100) == 3)
        for factor in [1, 2, 3] { #expect(DayTimeline.slotCount % factor == 0) }
    }

    @Test func addressesDropOnlyTheUsualScheme() {
        #expect(TargetRowView.address("https://example.com/") == "example.com")
        #expect(TargetRowView.address("https://example.com/health") == "example.com/health")
        #expect(TargetRowView.address("http://example.com") == "http://example.com")
    }

    /// An hour without checks is a gap in the pulse, and an hour where
    /// nothing answered is flat: neither may look like a healthy beat.
    @Test func thePulseTellsNoChecksFromNoAnswer() {
        var slots = Array(repeating: CheckSlot(), count: 72)
        slots[66] = CheckSlot(checks: 4, failures: 4)
        slots[69] = CheckSlot(checks: 4, failures: 0, averageMs: 100)
        let day = DayTimeline(start: Date(timeIntervalSince1970: 0), slotLength: 1200, slots: slots)
        #expect(HeartbeatView.beats(day, count: 3) == [.none, .flat, .pulse(LatencyScale.fraction(ms: 100))])
    }

    @Test func commonCheckErrorsAreTranslated() throws {
        let path = try #require(Bundle.main.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path))
        let failures: [CheckFailure] = [
            .hostNotFound, .timedOut, .cannotConnect, .offline, .connectionLost, .secureConnection,
            .certificateDate, .certificate, .invalidURL, .invalidResponse, .missingText,
        ]
        for failure in failures {
            #expect(vietnamese.localizedString(forKey: failure.message, value: nil, table: nil) != failure.message)
        }
        let status = "Expected status %lld, got %lld"
        #expect(vietnamese.localizedString(forKey: status, value: nil, table: nil) != status)
        #expect(CheckFailure.describe("Something else went wrong") == "Something else went wrong")
    }
}
