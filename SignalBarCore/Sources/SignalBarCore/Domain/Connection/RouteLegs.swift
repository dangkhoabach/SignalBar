import Foundation

/// One stretch of the way from this Mac to the internet.
public enum RouteLeg: Equatable, Sendable {
    /// The time this stretch adds to a round trip, counted from the last hop
    /// that answered: `silentHops` of them in between didn't.
    case measured(ms: Double, silentHops: Int)
    /// The hop at its end doesn't answer pings, or wasn't asked yet.
    case unknown
    /// Nothing answers from here on.
    case broken

    /// Splits the round trips to each hop (nearest first) into what each
    /// stretch adds.
    ///
    /// Routers answer pings when they have time, so a hop can look slower
    /// than the ones past it. A packet that came back from a farther hop in
    /// 8 ms passed the nearer one in 8 ms at most, so each round trip is
    /// capped by the ones after it, and the stretches add up to the last one.
    public static func split(roundTrips: [Double?], reachesInternet: Bool) -> [RouteLeg] {
        var capped = roundTrips
        var limit = Double.infinity
        for index in capped.indices.reversed() {
            guard let value = capped[index] else { continue }
            limit = min(limit, value)
            capped[index] = limit
        }
        let lastAnswer = capped.lastIndex { $0 != nil } ?? -1
        var previous = 0.0
        var silentHops = 0
        return capped.enumerated().map { index, value in
            guard let value else {
                silentHops += 1
                return !reachesInternet && index > lastAnswer ? .broken : .unknown
            }
            defer { (previous, silentHops) = (value, 0) }
            return .measured(ms: value - previous, silentHops: silentHops)
        }
    }
}
