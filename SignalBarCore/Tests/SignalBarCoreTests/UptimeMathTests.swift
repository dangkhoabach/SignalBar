import Foundation
import Testing
@testable import SignalBarCore

/// Checks every five minutes, so each speaks for ten at most.
@Suite struct UptimeMathTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static let newYork = TimeZone(identifier: "America/New_York")!

    /// 2026-06-10 00:00 UTC.
    private static let midnight = 1_781_049_600
    private static let minute = 60
    private static let hour = 3_600

    private func tally(
        _ checks: [(Int, CheckState)], from start: Int = midnight, interval: Int = 300, timeZone: TimeZone = utc
    ) -> UptimeTally {
        var tally = UptimeTally(timeZone: timeZone)
        for (index, check) in checks.enumerated() {
            tally.add(
                LoggedCheck(id: Int64(index + 1), targetID: 1, time: start + check.0, state: check.1, responseMs: 100, errorMessage: "HTTP 500"),
                reach: UptimeTally.reach(intervalSecs: interval)
            )
        }
        return tally
    }

    private func day(_ tally: UptimeTally, _ key: Int) -> DayTotals {
        tally.days[UptimeTally.Day(targetID: 1, key: key)] ?? DayTotals()
    }

    @Test func aSteadyDayIsWatchedFromTheFirstCheckToTheLast() {
        let result = day(tally((0..<288).map { ($0 * 300, .up) }), 20260610)
        #expect(result == DayTotals(upSecs: 287 * 300, downSecs: 0, checks: 288, failures: 0, unreachable: 0, okMsSum: 28_800))
    }

    @Test(arguments: [CheckState.up, .down]) func aNightAsleepCountsAsNeither(before: CheckState) {
        let result = tally([(0, before), (8 * Self.hour, .up)])
        let totals = day(result, 20260610)
        #expect(totals.upSecs == (before == .up ? 600 : 0))
        #expect(totals.downSecs == (before == .down ? 600 : 0))
        if before == .down {
            // The outage lasted until the check that found it over, but only
            // ten minutes of it were seen.
            let incident = result.ended.first?.incident
            #expect(incident?.endedAt == Self.midnight + 8 * Self.hour)
            #expect(incident?.downSecs == 600)
        }
    }

    @Test func aCheckThatIsLateLeavesNoGap() {
        #expect(day(tally([(0, .up), (540, .up), (840, .up)]), 20260610).upSecs == 840)
    }

    @Test func aCheckWithoutAConnectionSaysNothing() {
        let up = tally([(0, .up), (300, .unreachable), (600, .up)])
        #expect(day(up, 20260610) == DayTotals(upSecs: 300, downSecs: 0, checks: 3, failures: 0, unreachable: 1, okMsSum: 200))
        #expect(up.ended.isEmpty && up.states[1]?.openIncident == nil)

        // In the middle of an outage it neither ends it nor counts as a failure.
        let down = tally([(0, .down), (300, .unreachable), (600, .down), (900, .up)])
        #expect(down.ended.count == 1)
        #expect(down.ended.first?.incident.failedChecks == 2)
        #expect(down.ended.first?.incident.downSecs == 600)

        let first = tally([(0, .unreachable), (300, .up)])
        #expect(day(first, 20260610).upSecs == 0)
        #expect(first.ended.isEmpty)
    }

    @Test func midnightSplitsTheTimeButNotTheOutage() {
        let result = tally([(-200, .down), (100, .down), (400, .up)])
        #expect(day(result, 20260609).downSecs == 200)
        #expect(day(result, 20260610).downSecs == 400)
        #expect(day(result, 20260609).checks == 1)
        #expect(result.ended.count == 1)
        #expect(result.ended.first?.incident == IncidentRecord(
            startedAt: Self.midnight - 200, lastFailedAt: Self.midnight + 100, endedAt: Self.midnight + 400,
            downSecs: 600, failedChecks: 2, errorMessage: "HTTP 500"
        ))
    }

    /// 2026-03-08 has 23 hours in New York, 2026-11-01 has 25.
    @Test(arguments: [(20260308, 1_772_946_000, 23), (20261101, 1_793_505_600, 25)])
    func aDayIsAsLongAsTheClocksMakeIt(key: Int, start: Int, hours: Int) {
        let checks = (-2...(26 * 12)).map { ($0 * 300, CheckState.up) }
        let result = tally(checks, from: start, timeZone: Self.newYork)
        #expect(day(result, key).upSecs == hours * Self.hour)
        #expect(day(result, key).checks == hours * 12)
    }

    @Test func settingTheClockBackCountsNoTimeTwice() {
        // An hour of checks, the clock goes back by that hour, then two more.
        let first = (0...12).map { ($0 * 300, CheckState.up) }
        let again = (0...24).map { ($0 * 300, CheckState.up) }
        let result = tally(first + again)
        #expect(day(result, 20260610).upSecs == 24 * 300)
    }

    @Test func settingTheClockForwardLeavesAGap() {
        #expect(day(tally([(0, .up), (5 * Self.hour, .up), (5 * Self.hour + 300, .up)]), 20260610).upSecs == 900)
    }

    @Test func checksInTheSameSecondAddNoTime() {
        let result = tally([(0, .up), (0, .down), (0, .up), (300, .up)])
        #expect(day(result, 20260610).upSecs == 300)
        #expect(day(result, 20260610).downSecs == 0)
        #expect(result.ended.first?.incident.downSecs == 0)
    }

    @Test func aCheckMadeByHandCutsTheTimeWithoutAddingAny() {
        let result = tally([(0, .up), (120, .down), (180, .down), (300, .up), (600, .down), (900, .up)])
        let totals = day(result, 20260610)
        #expect(totals.upSecs == 420)
        #expect(totals.downSecs == 480)
        // One check that succeeded is all it takes to tell two outages apart.
        #expect(result.ended.map(\.incident.failedChecks) == [2, 1])
    }

    @Test func domainsDoNotMix() {
        var tally = UptimeTally(timeZone: Self.utc)
        for (index, item) in [(1, 0, CheckState.up), (2, 10, .down), (1, 300, .up), (2, 310, .up)].enumerated() {
            tally.add(LoggedCheck(id: Int64(index), targetID: Int64(item.0), time: Self.midnight + item.1, state: item.2), reach: 600)
        }
        #expect(tally.days[.init(targetID: 1, key: 20260610)]?.upSecs == 300)
        #expect(tally.days[.init(targetID: 2, key: 20260610)]?.downSecs == 300)
        #expect(tally.ended.map(\.targetID) == [2])
    }
}
