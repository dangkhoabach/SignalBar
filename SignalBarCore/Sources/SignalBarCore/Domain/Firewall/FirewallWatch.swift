import Foundation
import GRDB

/// Decides what the background watch reports, from the last state seen and
/// a fresh probe. Pure, so the rules for alerting are testable.
public enum FirewallWatch {
    public static func alerts(previous: FirewallState?, probe: FirewallProbe, server: String) -> [AlertMessage] {
        // The first look only records a baseline, and a server without ufw
        // has nothing to report.
        guard let previous, probe.hasUFW else { return [] }
        var alerts: [AlertMessage] = []
        if previous.enabled, !probe.enabled {
            alerts.append(.firewallDisabled(server: server))
        }
        if !probe.rulesStamp.isEmpty, probe.rulesStamp != previous.rulesStamp {
            alerts.append(.firewallRulesChanged(server: server))
        }
        return alerts
    }
}

/// The real `FirewallWatching`: the servers with the watch turned on, each
/// read without sudo over its own SSH session.
public struct SSHFirewallWatcher: FirewallWatching {
    private let repo: RemoteServerRepository
    private let manager: FirewallManager

    public init(dbQueue: DatabaseQueue, keychain: KeychainStoring = KeychainStore()) {
        repo = RemoteServerRepository(dbQueue: dbQueue, keychain: keychain)
        manager = FirewallManager(repo: repo)
    }

    public func watchedServers() throws -> [RemoteServer] {
        try repo.list().filter { $0.firewallWatch && $0.firewallAccess != .off }
    }

    public func probe(_ server: RemoteServer) async throws -> FirewallProbe {
        try await manager.probe(of: server)
    }
}
