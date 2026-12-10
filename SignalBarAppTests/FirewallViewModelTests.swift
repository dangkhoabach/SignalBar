import Foundation
import GRDB
import Testing
@testable import SignalBarCore
@testable import SignalBar

@MainActor
@Suite struct FirewallViewModelTests {
    private func record(_ ip: String, _ family: AddressFamily = .ipv4, minutesAgo: Double) -> PublicIPRecord {
        let date = Date(timeIntervalSinceNow: -minutesAgo * 60)
        return PublicIPRecord(family: family, ip: ip, firstSeenAt: date, lastSeenAt: date)
    }

    @Test func theNewestAddressOfEachFamilyIsCurrentAndTheRestArePrevious() {
        let history = [
            record("198.51.100.20", minutesAgo: 1),
            record("2001:db8::20", .ipv6, minutesAgo: 2),
            record("203.0.113.7", minutesAgo: 60),
            record("2001:DB8:0:0::9", .ipv6, minutesAgo: 90),
            // Back to an address it had before: still the current one.
            record("198.51.100.20", minutesAgo: 120),
        ]
        let addresses = FirewallViewModel.addresses(in: history)
        #expect(addresses.current == ["198.51.100.20", "2001:db8::20"])
        #expect(addresses.previous == ["203.0.113.7", "2001:db8::9"])
        #expect(FirewallViewModel.addresses(in: []).current.isEmpty)
    }

    @Test func labelsReadLikeUFWStatus() {
        let ssh = FirewallRule(action: .limit, proto: "tcp", destinationPort: "22", destination: "0.0.0.0/0", source: "0.0.0.0/0", family: .ipv4)
        #expect(FirewallLabels.destination(ssh) == "22/tcp")
        #expect(FirewallLabels.source(ssh) == AppLocale.string("Anywhere"))

        let app = FirewallRule(action: .allow, proto: "tcp", destinationPort: "80,443", destination: "0.0.0.0/0",
                               source: "203.0.113.0/24", destinationApp: "Nginx Full", family: .ipv4)
        #expect(FirewallLabels.destination(app) == "Nginx Full")
        #expect(FirewallLabels.source(app) == "203.0.113.0/24")

        let routed = FirewallRule(action: .deny, destination: "10.0.0.5", source: "0.0.0.0/0", interfaceIn: "eth0", family: .ipv4)
        #expect(FirewallLabels.destination(routed) == "10.0.0.5 " + AppLocale.string("Any port") + " (in eth0)")
        #expect(FirewallLabels.policy("REJECT") == AppLocale.string("reject"))
    }

    @Test func commandsAreShownTheWayPeopleTypeThem() {
        #expect(FirewallViewModel.shortUFW("/usr/sbin/ufw allow proto tcp from any to any port 22") == "ufw allow proto tcp from any to any port 22")
        #expect(FirewallViewModel.shortUFW("/usr/bin/fail2ban-client unban 203.0.113.50") == "fail2ban-client unban 203.0.113.50")
    }

    @Test func coreErrorsGetTheirOwnText() {
        #expect(FirewallViewModel.message(for: FirewallError.invalid(.commentTooLong)) == AppLocale.string("Keep the comment under 100 characters."))
        #expect(FirewallViewModel.message(for: SudoError.passwordRejected).contains("sudo"))
    }

    @Test func accessIsSavedAndTheWatchNeedsTheTabOn() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue)
        let server = try repo.addWithoutCredential(name: "Web", host: "192.0.2.10", username: "deploy", authMethod: .password)
        let viewModel = FirewallViewModel(database: app)
        viewModel.show(server)

        viewModel.setAccess(.manage, watch: true)
        #expect(try repo.get(id: server.id!)?.firewallAccess == .manage)
        #expect(try repo.get(id: server.id!)?.firewallWatch == true)
        #expect(viewModel.canManage)

        viewModel.setAccess(.off, watch: true)
        #expect(try repo.get(id: server.id!)?.firewallWatch == false)
        #expect(!viewModel.canManage)
    }
}

/// The tab's view model against the lab server in
/// `SignalBarCore/Tests/FirewallLab`, the way the tab drives it. Skipped
/// unless the lab is running and its address reaches the test process
/// (xcodebuild passes `TEST_RUNNER_`-prefixed variables on):
///
///     eval "$(scripts/firewall-lab.sh)"
///     TEST_RUNNER_SIGNALBAR_FIREWALL_LAB=$SIGNALBAR_FIREWALL_LAB \
///     TEST_RUNNER_SIGNALBAR_FIREWALL_LAB_KEY=$SIGNALBAR_FIREWALL_LAB_KEY \
///     xcodebuild test … -only-testing:SignalBarAppTests/FirewallViewModelLabTests
private enum FirewallLabEnvironment {
    static let values = ProcessInfo.processInfo.environment
    static var configured: Bool {
        values["SIGNALBAR_FIREWALL_LAB"] != nil && values["SIGNALBAR_FIREWALL_LAB_KEY"] != nil
    }
}

@MainActor
@Suite(.serialized, .enabled(if: FirewallLabEnvironment.configured))
struct FirewallViewModelLabTests {
    private static let environment = FirewallLabEnvironment.values

    private static var endpoint: (host: String, port: Int) {
        let parts = (environment["SIGNALBAR_FIREWALL_LAB"] ?? "").split(separator: ":")
        return (String(parts.first ?? "127.0.0.1"), Int(parts.last ?? "2222") ?? 2222)
    }

    private static func key() throws -> String {
        try String(contentsOfFile: environment["SIGNALBAR_FIREWALL_LAB_KEY"] ?? "", encoding: .utf8)
    }

    /// Runs `commands` as root on the lab, the way someone on the server would.
    private static func onServer(_ commands: [String]) async throws {
        let root = try await SSHCommandRunner.connect(
            host: endpoint.host, port: endpoint.port, username: "nopass",
            credential: .privateKey(pem: try key(), passphrase: nil), pinnedHostKeyFingerprint: nil
        )
        for command in commands {
            let result = try await root.runSudo(command, password: nil)
            #expect(result.exitCode == 0, "\(command): \(result.stderr)")
        }
        try await root.close()
    }

    private static func reset() async throws {
        try await onServer([
            "/usr/sbin/ufw --force reset",
            "/bin/sh -c 'rm -f /etc/ufw/*.rules.20* /etc/ufw/*.signalbar; systemctl stop signalbar-firewall-revert.timer 2>/dev/null; true'",
            "/usr/sbin/ufw allow 22/tcp",
            "/usr/sbin/ufw --force enable",
            "/usr/bin/fail2ban-client set sshd banip 203.0.113.50",
        ])
    }

    private func makeViewModel() throws -> (FirewallViewModel, AppDatabase) {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let keychain = FakeKeychainStore()
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: keychain)
        var server = try repo.add(NewRemoteServerInput(
            name: "Lab", host: Self.endpoint.host, port: Self.endpoint.port, username: "deploy",
            credential: .privateKey(pem: try Self.key(), passphrase: nil), sudoMode: .password
        ))
        try repo.setSudoPassword("labpass", for: server)
        server.firewallAccess = .manage
        server = try repo.update(server)
        let viewModel = FirewallViewModel(database: app, keychain: keychain)
        viewModel.show(server)
        return (viewModel, app)
    }

    /// Waits for the read or change the view model started to finish.
    private func settle(_ viewModel: FirewallViewModel) async throws {
        for _ in 0..<600 where viewModel.isBusy {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!viewModel.isBusy)
    }

    @Test func readsChangesAndUndoes() async throws {
        try await Self.reset()
        let (viewModel, _) = try makeViewModel()
        viewModel.refresh()
        try await settle(viewModel)
        #expect(viewModel.loadError == nil)
        #expect(viewModel.rows.count == 1 && viewModel.sshRowNumber == 1)
        #expect(viewModel.snapshot?.bans?.first?.addresses == ["203.0.113.50"])
        #expect(viewModel.myAddress != nil)

        // Add, then undo from the banner.
        let web = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("8080"), comment: "Thiết bị ATC")
        viewModel.apply(.add(web, position: .end))
        try await settle(viewModel)
        #expect(viewModel.banner?.style == .success)
        #expect(viewModel.rows.map(\.rule.destinationPort) == ["22", "8080"])
        #expect(viewModel.filteredRows.count == 2)
        viewModel.searchText = "atc"
        #expect(viewModel.filteredRows.map(\.number) == [2])
        viewModel.searchText = ""
        let undo = try #require(viewModel.banner?.undo)
        viewModel.undo(undo)
        try await settle(viewModel)
        #expect(viewModel.banner?.style == .success)
        #expect(viewModel.rows.map(\.rule.destinationPort) == ["22"])

        // Unban.
        viewModel.unban("203.0.113.50")
        try await settle(viewModel)
        #expect(viewModel.snapshot?.bans?.first?.addresses.isEmpty == true)
        #expect(viewModel.banner?.undo == nil)
    }

    @Test func showsChangesMadeOnTheServerAndRefusesStaleOnes() async throws {
        try await Self.reset()
        let (viewModel, _) = try makeViewModel()
        viewModel.refresh()
        try await settle(viewModel)

        // Someone adds a rule on the server: the next look lists it as new.
        try await Self.onServer(["/usr/sbin/ufw allow 5432/tcp"])
        viewModel.refresh()
        try await settle(viewModel)
        #expect(viewModel.addedOutside.map(\.destinationPort) == ["5432", "5432"])
        #expect(viewModel.removedOutside.isEmpty)

        // And while the tab still shows the old list, a change is refused
        // and the list is read again.
        try await Self.onServer(["/usr/sbin/ufw delete allow 5432/tcp"])
        viewModel.apply(.add(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("8443")), position: .end))
        try await settle(viewModel)
        #expect(viewModel.banner?.style == .failure)
        #expect(viewModel.banner?.text == FirewallViewModel.message(for: FirewallError.changedOnServer))
        try await settle(viewModel)
        #expect(viewModel.rows.map(\.rule.destinationPort) == ["22"])
    }

    @Test func lockoutIsRefusedBeforeAnythingRuns() async throws {
        try await Self.reset()
        let (viewModel, _) = try makeViewModel()
        viewModel.refresh()
        try await settle(viewModel)
        let ssh = try #require(viewModel.rows.first.flatMap { FirewallRuleSpec($0.rule) })
        guard case .failure(.wouldLockOut)? = viewModel.preview(.delete(ssh, number: 1)) else {
            Issue.record("Deleting the only SSH rule should be refused")
            return
        }
        viewModel.apply(.delete(ssh, number: 1))
        try await settle(viewModel)
        #expect(viewModel.banner?.style == .failure)
        #expect(viewModel.rows.count == 1)
    }

    @Test func aRuleForAnOldAddressMovesToTheCurrentOne() async throws {
        try await Self.reset()
        let (viewModel, app) = try makeViewModel()
        // The Connection tab saw this Mac at 203.0.113.9 before 198.51.100.20.
        let connection = ConnectionRepository(dbQueue: app.dbQueue)
        func address(_ ip: String) -> PublicAddress { PublicAddress(family: .ipv4, ip: ip) }
        try connection.record(address("203.0.113.9"), at: Date(timeIntervalSinceNow: -3600))
        try connection.record(address("198.51.100.20"))
        try await Self.onServer(["/usr/sbin/ufw allow proto tcp from 203.0.113.9 to any port 9000 comment 'Office'"])

        viewModel.refresh()
        try await settle(viewModel)
        let old = try #require(viewModel.rows.first { $0.rule.source == "203.0.113.9" })
        #expect(viewModel.usesPreviousAddress(old))
        viewModel.replacePreviousAddress(in: old)
        try await settle(viewModel)
        #expect(viewModel.banner?.style == .success)
        let moved = try #require(viewModel.rows.first { $0.rule.destinationPort == "9000" })
        #expect(moved.rule.source == viewModel.myAddress && moved.rule.comment == "Office")
        #expect(!viewModel.rows.contains { $0.rule.source == "203.0.113.9" })
    }
}
