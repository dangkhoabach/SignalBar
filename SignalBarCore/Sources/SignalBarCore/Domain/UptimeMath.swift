import Foundation

/// What one check says about a domain.
enum CheckState: Int, Sendable {
    case down = 0
    case up = 1
    /// This Mac had no connection, so the check says nothing about the domain.
    case unreachable = 2
}

/// A check as the uptime history reads it. Times are whole seconds since
/// 1970: every sum is then an integer, and no second is lost to rounding.
struct LoggedCheck: Equatable, Sendable {
    var id: Int64
    var targetID: Int64
    var time: Int
    var state: CheckState
    var responseMs: Int?
    var errorMessage: String?
}

/// A run of failed checks. Checks that said nothing, and time without checks,
/// neither open nor close one.
struct IncidentRecord: Equatable, Sendable {
    /// `nil` until it is saved.
    var id: Int64?
    var startedAt: Int
    var lastFailedAt: Int
    var endedAt: Int?
    /// The part of it that was watched, which is less than its length when
    /// this Mac slept through some of it.
    var downSecs = 0
    var failedChecks = 1
    /// Why the first check of it failed.
    var errorMessage: String?
}

/// One domain's calendar day, summed up. What is in neither `upSecs` nor
/// `downSecs` was not watched.
struct DayTotals: Equatable, Sendable {
    var upSecs = 0
    var downSecs = 0
    var checks = 0
    var failures = 0
    var unreachable = 0
    /// Response times of the checks that succeeded, added up.
    var okMsSum = 0
}

/// Where a domain's sums stand after its latest check.
struct LedgerState: Equatable, Sendable {
    var checkedAt: Int
    var state: CheckState
    /// Everything before this is counted already. Later than `checkedAt` only
    /// after the clock was set back, when it keeps an hour from counting twice.
    var countedTo: Int
    var openIncident: IncidentRecord?
}

/// Calendar days as numbers like 20261229.
///
/// Remembers the last day it was asked about: checks arrive in order, and
/// asking `Calendar` for each of a few million would take longer than all the
/// rest.
struct CalendarDays: Sendable {
    let calendar: Calendar
    private var interval = 0..<0
    private var key = 0

    init(timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    /// The day `time` is in, and when that day ends: 23 or 25 hours after it
    /// began where the clocks change.
    mutating func day(of time: Int) -> (key: Int, end: Int) {
        if !interval.contains(time) {
            let date = Date(timeIntervalSince1970: TimeInterval(time))
            let start = calendar.startOfDay(for: date)
            let end = calendar.date(byAdding: .day, value: 1, to: start).map { calendar.startOfDay(for: $0) } ?? start
            interval = Int(start.timeIntervalSince1970)..<max(Int(end.timeIntervalSince1970), time + 1)
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            key = (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
        }
        return (key, interval.upperBound)
    }

    /// The other way round: from the start of the day `key` to the start of the next.
    func interval(of key: Int) -> DateInterval? {
        calendar.date(from: DateComponents(year: key / 10_000, month: key / 100 % 100, day: key % 100))
            .flatMap { calendar.dateInterval(of: .day, for: $0) }
    }
}

/// Turns checks, in the order they were written, into days and incidents.
///
/// A check speaks for the time until the next one, but never for longer than
/// `reach`: after that nobody was looking, and the time counts as neither up
/// nor down. So a Mac asleep overnight leaves a gap instead of eight hours of
/// whatever the last check said.
struct UptimeTally: Sendable {
    struct Day: Hashable, Sendable {
        var targetID: Int64
        var key: Int
    }

    var states: [Int64: LedgerState]
    /// What these checks add to each day.
    private(set) var days: [Day: DayTotals] = [:]
    /// Incidents these checks ended, oldest first.
    private(set) var ended: [(targetID: Int64, incident: IncidentRecord)] = []
    private var calendar: CalendarDays

    init(states: [Int64: LedgerState] = [:], timeZone: TimeZone) {
        self.states = states
        calendar = CalendarDays(timeZone: timeZone)
    }

    /// Two intervals: the next check is regularly some seconds late, and one
    /// that is late by a whole round must not open a gap.
    static func reach(intervalSecs: Int) -> Int { 2 * intervalSecs }

    /// The time the latest check speaks for, up to `time`.
    static func span(of state: LedgerState, until time: Int, reach: Int) -> Range<Int>? {
        guard state.state != .unreachable else { return nil }
        let start = max(state.checkedAt, state.countedTo)
        let end = min(time, state.checkedAt + reach)
        return start < end ? start..<end : nil
    }

    mutating func add(_ check: LoggedCheck, reach: Int) {
        let target = check.targetID
        var incident: IncidentRecord?
        var countedTo = check.time

        if let last = states[target] {
            incident = last.openIncident
            countedTo = max(last.countedTo, check.time)
            if let span = Self.span(of: last, until: check.time, reach: reach) {
                count(span, as: last.state, target: target)
                if last.state == .down { incident?.downSecs += span.count }
            }
        }

        var totals = DayTotals()
        totals.checks = 1
        switch check.state {
        case .up:
            totals.okMsSum = check.responseMs ?? 0
            if var over = incident {
                over.endedAt = check.time
                ended.append((target, over))
                incident = nil
            }
        case .down:
            totals.failures = 1
            if incident == nil {
                incident = IncidentRecord(startedAt: check.time, lastFailedAt: check.time, errorMessage: check.errorMessage)
            } else {
                incident?.lastFailedAt = check.time
                incident?.failedChecks += 1
            }
        case .unreachable:
            totals.unreachable = 1
        }
        days[Day(targetID: target, key: calendar.day(of: check.time).key), default: DayTotals()] += totals
        states[target] = LedgerState(checkedAt: check.time, state: check.state, countedTo: countedTo, openIncident: incident)
    }

    /// Splits a span at every midnight in it.
    private mutating func count(_ span: Range<Int>, as state: CheckState, target: Int64) {
        var start = span.lowerBound
        while start < span.upperBound {
            let day = calendar.day(of: start)
            let end = min(day.end, span.upperBound)
            var totals = DayTotals()
            if state == .up { totals.upSecs = end - start } else { totals.downSecs = end - start }
            days[Day(targetID: target, key: day.key), default: DayTotals()] += totals
            start = end
        }
    }
}

extension DayTotals {
    static func += (total: inout DayTotals, more: DayTotals) {
        total.upSecs += more.upSecs
        total.downSecs += more.downSecs
        total.checks += more.checks
        total.failures += more.failures
        total.unreachable += more.unreachable
        total.okMsSum += more.okMsSum
    }
}
