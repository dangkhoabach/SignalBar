import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct FirewallWatchTests {
    private func state(enabled: Bool = true, stamp: String = "1 10 1 20") -> FirewallState {
        FirewallState(enabled: enabled, rulesStamp: stamp, rules: nil, checkedAt: Date())
    }

    private func probe(enabled: Bool = true, stamp: String = "1 10 1 20", ufw: Bool = true) -> FirewallProbe {
        var probe = FirewallProbe()
        probe.hasUFW = ufw
        probe.enabled = enabled
        probe.rulesStamp = stamp
        return probe
    }

    @Test func theFirstLookOnlyRecords() {
        #expect(FirewallWatch.alerts(previous: nil, probe: probe(enabled: false), server: "Web").isEmpty)
    }

    @Test func reportsTurnedOffAndChangedRules() {
        #expect(FirewallWatch.alerts(previous: state(), probe: probe(), server: "Web").isEmpty)
        #expect(FirewallWatch.alerts(previous: state(), probe: probe(enabled: false), server: "Web") == [.firewallDisabled(server: "Web")])
        #expect(FirewallWatch.alerts(previous: state(), probe: probe(stamp: "2 11 1 20"), server: "Web") == [.firewallRulesChanged(server: "Web")])
        // Turned back on is not an alarm.
        #expect(FirewallWatch.alerts(previous: state(enabled: false), probe: probe(), server: "Web").isEmpty)
        #expect(FirewallWatch.alerts(previous: state(), probe: probe(ufw: false), server: "Web").isEmpty)
    }

    private actor Watcher: FirewallWatching {
        let servers: [RemoteServer]
        var probes: [FirewallProbe]
        private(set) var count = 0

        init(servers: [RemoteServer], probes: [FirewallProbe]) {
            self.servers = servers
            self.probes = probes
        }

        nonisolated func watchedServers() throws -> [RemoteServer] { servers }

        func probe(_ server: RemoteServer) async throws -> FirewallProbe {
            count += 1
            return probes.count > 1 ? probes.removeFirst() : probes[0]
        }
    }

    private actor Notifier: NotificationSending {
        private(set) var titles: [String] = []
        func notify(title: String, body: String, route: String?) async { titles.append(title) }
    }

    private actor Webhook: AlertWebhookSending {
        func send(title: String, body: String, route: String?) async {}
    }

    @Test func theSchedulerAlertsOnceForEachChangeItDidNotMake() async throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: InMemoryKeychainStore())
        var server = try repo.add(NewRemoteServerInput(name: "Web", host: "192.0.2.10", username: "deploy", credential: .password("x")))
        server.firewallAccess = .read
        server.firewallWatch = true
        server = try repo.update(server)

        let settingsRepo = SettingsRepository(dbQueue: app.dbQueue)
        var settings = try settingsRepo.load()
        settings.notificationsEnabled = true
        try settingsRepo.update(settings)

        let watcher = Watcher(servers: [server], probes: [probe(), probe(), probe(enabled: false, stamp: "2 11 1 20"), probe(enabled: false, stamp: "2 11 1 20")])
        let notifier = Notifier()
        let scheduler = Scheduler(
            dbQueue: app.dbQueue, notifier: notifier, reportSender: NoReport(),
            webhookSender: Webhook(), firewallWatcher: watcher
        )
        let stateStore = SchedulerStateStore(dbQueue: app.dbQueue)
        for _ in 0..<4 {
            try stateStore.markFirewallWatched(at: .distantPast)
            await scheduler.tick()
        }
        #expect(await watcher.count == 4)
        #expect(await notifier.titles == ["Web: the firewall was turned off", "Web: firewall rules changed"])

        // Not due again straight away.
        await scheduler.tick()
        #expect(await watcher.count == 4)
    }

    private struct NoReport: ReportSending {
        func sendReport(label: String, days: Int) async -> Bool { true }
    }

    @Test func findsRulesForAnOldAddress() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: InMemoryKeychainStore())
        let web = try repo.add(NewRemoteServerInput(name: "Web", host: "192.0.2.10", username: "deploy", credential: .password("x")))
        let db = try repo.add(NewRemoteServerInput(name: "DB", host: "192.0.2.11", username: "deploy", credential: .password("x")))
        let states = FirewallStateRepository(dbQueue: app.dbQueue)
        try states.save(FirewallFixtures.snapshot(rules: FirewallFixtures.rulesFiles), serverId: web.id!)
        try states.save(FirewallFixtures.snapshot(), serverId: db.id!)
        // Only seen by the watch: no rules to look at.
        let other = try repo.add(NewRemoteServerInput(name: "Other", host: "192.0.2.12", username: "deploy", credential: .password("x")))
        try states.saveWatch(enabled: true, rulesStamp: "x", serverId: other.id!)

        let found = try states.rules(withSource: "203.0.113.7")
        #expect(found.map(\.serverName) == ["Web"])
        #expect(found.first?.rule.destinationPort == "65000:65008")
        #expect(try states.rules(withSource: "198.51.100.99").isEmpty)
        #expect(try states.rules(withSource: "not an address").isEmpty)

        // The watch keeps the rules the tab read.
        try states.saveWatch(enabled: false, rulesStamp: "y", serverId: web.id!)
        let state = try states.state(serverId: web.id!)
        #expect(state?.enabled == false && state?.rulesStamp == "y" && state?.rules?.isEmpty == false)
    }
}
