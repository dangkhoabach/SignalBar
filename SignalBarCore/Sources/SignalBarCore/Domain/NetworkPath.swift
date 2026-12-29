import Network
import os

/// Whether this Mac has a network at all, as macOS sees it.
struct NetworkPath: Sendable {
    var isAvailable: @Sendable () -> Bool

    /// One monitor for the app's lifetime. Until its first answer, which takes
    /// a moment after launch, the network counts as there.
    static let current: NetworkPath = {
        let isUp = OSAllocatedUnfairLock(initialState: true)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in isUp.withLock { $0 = path.status != .unsatisfied } }
        monitor.start(queue: DispatchQueue(label: "SignalBar.NetworkPath"))
        return NetworkPath { withExtendedLifetime(monitor) { isUp.withLock { $0 } } }
    }()

    /// Returns once there is a network, or after `limit` of time awake: a Mac
    /// that falls asleep in between goes on waiting when it wakes.
    func waitUntilAvailable(limit: Duration) async {
        let end = SuspendingClock.now + limit
        while !isAvailable(), SuspendingClock.now < end {
            guard (try? await Task.sleep(for: .milliseconds(200), clock: .suspending)) != nil else { return }
        }
    }
}
