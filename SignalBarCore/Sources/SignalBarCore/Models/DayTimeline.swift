import Foundation

/// The checks of one stretch of time, summed up.
public struct CheckSlot: Equatable, Sendable {
    public var checks: Int
    public var failures: Int
    /// Average response time of the checks that succeeded.
    public var averageMs: Double?

    public init(checks: Int = 0, failures: Int = 0, averageMs: Double? = nil) {
        self.checks = checks
        self.failures = failures
        self.averageMs = averageMs
    }

    /// Nothing was checked: the Mac was asleep, or the domain was paused or
    /// not added yet. That says nothing about the domain, good or bad.
    public var isEmpty: Bool { checks == 0 }

    /// Several slots as one; averages weigh each slot by its successful checks.
    static func merged(_ slots: some Sequence<CheckSlot>) -> CheckSlot {
        var total = CheckSlot()
        var weight = 0
        var sum = 0.0
        for slot in slots {
            total.checks += slot.checks
            total.failures += slot.failures
            if let average = slot.averageMs {
                let successes = slot.checks - slot.failures
                weight += successes
                sum += average * Double(successes)
            }
        }
        total.averageMs = weight > 0 ? sum / Double(weight) : nil
        return total
    }
}

/// The last 24 hours of checks, oldest slot first; the last one is still running.
public struct DayTimeline: Equatable, Sendable {
    /// 20 minutes: four checks at the default interval, and 72 slots a day,
    /// which merge evenly into 36 or 24 where there is less room.
    public static let slotSecs = 1200
    public static let slotCount = 86_400 / slotSecs

    public let start: Date
    public let slotLength: TimeInterval
    public internal(set) var slots: [CheckSlot]

    public init(start: Date, slotLength: TimeInterval, slots: [CheckSlot]) {
        self.start = start
        self.slotLength = slotLength
        self.slots = slots
    }

    /// An empty day. Slots start on the clock's 20 minutes, so a bar keeps
    /// its meaning while the day moves on.
    public init(endingAt now: Date) {
        let running = Int(now.timeIntervalSince1970) / Self.slotSecs
        self.init(
            start: Date(timeIntervalSince1970: TimeInterval((running - Self.slotCount + 1) * Self.slotSecs)),
            slotLength: TimeInterval(Self.slotSecs),
            slots: Array(repeating: CheckSlot(), count: Self.slotCount)
        )
    }

    /// The same day in fewer, longer slots.
    public func merged(by factor: Int) -> DayTimeline {
        guard factor > 1 else { return self }
        let merged = stride(from: 0, to: slots.count, by: factor).map {
            CheckSlot.merged(slots[$0..<min($0 + factor, slots.count)])
        }
        return DayTimeline(start: start, slotLength: slotLength * Double(factor), slots: merged)
    }

    /// Several domains' days as one, from one `dayTimelines` call (the same slots).
    public static func combined(_ timelines: some Collection<DayTimeline>) -> DayTimeline? {
        guard var result = timelines.first else { return nil }
        for index in result.slots.indices {
            result.slots[index] = CheckSlot.merged(timelines.map { $0.slots[index] })
        }
        return result
    }

    public func interval(ofSlot index: Int) -> DateInterval {
        DateInterval(start: start.addingTimeInterval(Double(index) * slotLength), duration: slotLength)
    }
}

/// A target that is failing now.
public struct Outage: Equatable, Sendable {
    /// Its first failed check since it last answered.
    public var since: Date
    /// `nil` when no successful check is left in the history.
    public var lastAnswerAt: Date?

    public init(since: Date, lastAnswerAt: Date?) {
        self.since = since
        self.lastAnswerAt = lastAnswerAt
    }
}
