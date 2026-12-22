import Testing
@testable import SignalBarCore

@Suite struct RouteLegsTests {
    @Test func eachStretchIsWhatItAddsAndTheyAddUp() {
        let legs = RouteLeg.split(roundTrips: [2, 7, 32], reachesInternet: true)
        #expect(legs == [.measured(ms: 2, silentHops: 0), .measured(ms: 5, silentHops: 0), .measured(ms: 25, silentHops: 0)])
    }

    /// A router slow to answer pings isn't slow to pass packets on.
    @Test func aHopSlowerThanTheOnesPastItIsCapped() {
        let legs = RouteLeg.split(roundTrips: [2, 40, 10], reachesInternet: true)
        #expect(legs == [.measured(ms: 2, silentHops: 0), .measured(ms: 8, silentHops: 0), .measured(ms: 0, silentHops: 0)])
    }

    @Test func aSilentHopIsCountedIntoTheNextStretch() {
        let legs = RouteLeg.split(roundTrips: [2, nil, 32], reachesInternet: true)
        #expect(legs == [.measured(ms: 2, silentHops: 0), .unknown, .measured(ms: 30, silentHops: 1)])
    }

    /// Some networks drop pings while the web works: that isn't a break.
    @Test func nothingIsBrokenWhileTheInternetAnswersInAnotherWay() {
        #expect(RouteLeg.split(roundTrips: [2, nil, nil], reachesInternet: true) == [.measured(ms: 2, silentHops: 0), .unknown, .unknown])
    }

    @Test func theWayIsBrokenPastTheLastHopThatAnswers() {
        #expect(RouteLeg.split(roundTrips: [2, 7, nil], reachesInternet: false)
            == [.measured(ms: 2, silentHops: 0), .measured(ms: 7 - 2, silentHops: 0), .broken])
        #expect(RouteLeg.split(roundTrips: [nil, nil, nil], reachesInternet: false) == [.broken, .broken, .broken])
    }
}
