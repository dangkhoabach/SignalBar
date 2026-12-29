import Foundation
import SignalBarCore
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
