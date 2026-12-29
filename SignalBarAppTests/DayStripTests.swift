import Foundation
import SwiftUI
@testable import SignalBarCore
import Testing
@testable import SignalBar

@Suite struct DayStripTests {
    private let calendar = Calendar.current
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 12))!

    private func cell(_ day: Int, up: Int = 0, down: Int = 0) -> DayStrip.Cell {
        let start = calendar.date(from: DateComponents(year: 2026, month: 6, day: day))!
        return DayStrip.Cell(start: start, lastDay: start, upSecs: up, downSecs: down, lengthSecs: 86_400)
    }

    @Test func aStripHasEveryDayUpToToday() {
        let cells = DayStrip.cells([], count: 7, now: now)
        #expect(cells.map { calendar.dayKey(of: $0.start) } == Array(20260604...20260610))
        #expect(cells.allSatisfy { $0.watchedSecs == 0 })
        // Today has only been going on for half a day.
        #expect(cells.last?.lengthSecs == 43_200)
    }

    @Test func daysAreMatchedAcrossGaps() {
        var records: [DayRecord] = []
        for (day, up) in [(20260601, 1), (20260605, 5), (20260609, 9)] {
            records.append(DayRecord(day: day, upSecs: up, downSecs: 0, checks: 1, unreachable: 0))
        }
        #expect(DayStrip.cells(records, count: 7, now: now).map(\.upSecs) == [0, 5, 0, 0, 0, 9, 0])
    }

    /// Each cell is in the shape of its colour, and red never lies on blue.
    @Test func aCellIsDrawnOnceInItsColour() {
        let cells = [cell(1), cell(2, up: 80_000), cell(3, up: 60_000, down: 20_000), cell(4, up: 1_000), cell(5, down: 80_000), cell(6, up: 80_000)]
        let shapes = DayStrip.shapes(cells, step: 10, height: 44, hovered: nil)
        #expect(shapes.empty.boundingRect == CGRect(x: 0, y: 41, width: 7, height: 3))
        #expect(shapes.normal.boundingRect == CGRect(x: 10, y: 0, width: 17, height: 44))
        #expect(shapes.pale.boundingRect == CGRect(x: 30, y: 0, width: 7, height: 44))
        #expect(shapes.bright.boundingRect == CGRect(x: 50, y: 0, width: 7, height: 44))
        #expect(shapes.down.contains(CGPoint(x: 23, y: 40)) && !shapes.normal.contains(CGPoint(x: 23, y: 40)))
        #expect(shapes.down.contains(CGPoint(x: 43, y: 5)))
    }

    @Test func aDayKeyIsReadBackAsTheSameDay() {
        #expect(calendar.date(ofDayKey: 20260610) == calendar.startOfDay(for: now))
    }

    /// Never narrower than can be told apart; a week is never merged.
    @Test(arguments: [(738, 30, 1), (738, 90, 1), (460, 90, 2), (240, 90, 3), (60, 7, 1), (460, 365, 7)] as [(CGFloat, Int, Int)])
    func daysAreMergedWhereThereIsLessRoom(width: CGFloat, days: Int, factor: Int) {
        #expect(DayStrip.mergeFactor(width: width, days: days) == factor)
    }

    @Test func mergedCellsEndWithTodayAndLoseNothing() {
        let cells = (1...7).map { cell($0, up: $0, down: 1) }
        let merged = DayStrip.merged(cells, by: 3)
        #expect(merged.count == 3)
        #expect(merged.last?.start == cells[4].start && merged.last?.lastDay == cells[6].start)
        #expect(merged.first?.lengthSecs == 86_400)
        #expect(merged.reduce(0) { $0 + $1.upSecs } == 28 && merged.reduce(0) { $0 + $1.downSecs } == 7)
        #expect(DayStrip.merged(cells, by: 1) == cells)
    }

    /// A domain added yesterday must not make the days before it look unwatched.
    @Test func severalDomainsAddUpOnlyWhereTheyWereWatched() {
        let old = [cell(1, up: 80_000), cell(2, up: 80_000, down: 400), cell(3)]
        let new = [cell(1), cell(2, up: 80_000), cell(3)]
        let combined = DayStrip.combined([old, new])
        #expect(combined.map(\.lengthSecs) == [86_400, 172_800, 0])
        #expect(combined.map(\.upSecs) == [80_000, 160_000, 0])
        #expect(combined[1].downSecs == 400)
        #expect(!DayStrip.isBarelyWatched(combined[0]))
        #expect(DayStrip.combined([]).isEmpty)
    }

    @Test func redIsTheShareOfTheTimeWatched() {
        #expect(DayStrip.redHeight(of: cell(1, up: 86_400), in: 44) == 0)
        // A minute is still seen.
        #expect(DayStrip.redHeight(of: cell(1, up: 86_340, down: 60), in: 44) == 4)
        #expect(DayStrip.redHeight(of: cell(1, up: 60_000, down: 20_000), in: 44) == 11)
        #expect(DayStrip.redHeight(of: cell(1, up: 40_000, down: 40_000), in: 44) == 44)
    }

    @Test func aDayWatchedForLessThanHalfOfItIsPale() {
        #expect(DayStrip.isBarelyWatched(cell(1, up: 43_000)))
        #expect(!DayStrip.isBarelyWatched(cell(1, up: 40_000, down: 3_200)))
    }

    @Test(arguments: [(0, "0 min"), (40, "40 sec"), (1_500, "25 min"), (18_000, "5 hr"), (103_020, "28 hr 37 min"), (273_600, "3 days 4 hr")])
    func aDurationHasItsTwoLargestUnitsAndNoComma(secs: Int, text: String) {
        #expect(UptimeText.duration(secs, locale: Locale(identifier: "en_US")) == text)
    }
}
