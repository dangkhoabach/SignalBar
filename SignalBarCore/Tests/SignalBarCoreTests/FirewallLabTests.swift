import Foundation
import GRDB
import Testing
@testable import SignalBarCore

/// Runs the firewall code against a real server: the lab container in
/// `Tests/FirewallLab`. Skipped unless the lab is running:
///
///     eval "$(scripts/firewall-lab.sh)"
///     swift test --package-path SignalBarCore --filter FirewallLabTests
///
/// Every change is made inside that container, never anywhere else.
@Suite(.serialized, .enabled(if: FirewallLab.configured))
struct FirewallLabTests {
    @Test func sudoPasswordGoesThroughStandardInput() async throws {
        let deploy = try await FirewallLab.connect("deploy")
        let right = try await deploy.runSudo("id -u", password: Data("labpass".utf8))
        #expect(right.exitCode == 0 && right.stdout == "0\n")
        #expect(!right.stderr.contains(SudoPromptWatcher.prompt))

        let started = Date()
        await #expect(throws: SudoError.passwordRejected) {
            _ = try await deploy.runSudo("id -u", password: Data("wrong".utf8))
        }
        #expect(Date().timeIntervalSince(started) < 10)

        let passwordless = try await deploy.runSudo("id -u", password: nil)
        #expect(passwordless.exitCode == 1 && passwordless.stderr.contains("a password is required"))
        try await deploy.close()

        let nopass = try await FirewallLab.connect("nopass")
        #expect(try await nopass.runSudo("id -u", password: nil).stdout == "0\n")
        // A server that doesn't ask never receives the password.
        let unasked = try await nopass.runSudo("timeout 2 cat", password: Data("labpass".utf8))
        #expect(unasked.exitCode == 124 && unasked.stdout.isEmpty)
        try await nopass.close()

        let nosudo = try await FirewallLab.connect("nosudo")
        let refused = try await nosudo.runSudo("id -u", password: Data("labpass".utf8))
        #expect(refused.exitCode != 0 && refused.stderr.contains("not in the sudoers file"))
        try await nosudo.close()
    }

    /// A refused sign-in says so, instead of reading like a network error.
    @Test func refusedSignInIsReportedAsSuch() async throws {
        await #expect(throws: SSHCommandRunnerError.authenticationFailed) {
            _ = try await FirewallLab.connect("no-such-user")
        }
        await #expect(throws: SSHCommandRunnerError.authenticationFailed) {
            _ = try await FirewallLab.connect("deploy", credential: .password("not-the-password"))
        }
    }

    @Test func readsAndChangesRules() async throws {
        try await FirewallLab.reset()
        let lab = try FirewallLab.makeManager()
        let manager = lab.manager
        var snapshot = try await manager.snapshot(of: lab.server)

        #expect(snapshot.probe.enabled && snapshot.probe.hasFail2ban && snapshot.probe.hasSystemdRun)
        #expect(snapshot.rows.count == 1 && snapshot.rows[0].families == [.ipv4, .ipv6])
        #expect(snapshot.sshRowNumber == 1)
        #expect(snapshot.probe.connection?.serverPort == 22)
        #expect(snapshot.bans?.first { $0.jail == "sshd" }?.addresses.contains("203.0.113.50") == true)
        #expect(snapshot.probe.profiles.contains { $0.name == "OpenSSH" })

        // Add, with a Vietnamese comment.
        let device = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("8080"), comment: "Thiết bị ATC")
        snapshot = try await lab.expectApplied(.add(device, position: .end), seen: snapshot)
        #expect(snapshot.rows.map(\.rule.destinationPort) == ["22", "8080"])
        #expect(snapshot.rows[1].rule.comment == "Thiết bị ATC" && snapshot.rows[1].families == [.ipv4, .ipv6])

        // A deny on top, for one network.
        let block = FirewallRuleSpec(action: .deny, target: .any, source: "192.0.2.0/24")
        snapshot = try await lab.expectApplied(.add(block, position: .top), seen: snapshot)
        #expect(snapshot.rows[0].rule.source == "192.0.2.0/24" && snapshot.rows[0].families == [.ipv4])

        // Inserted before a paired row: both halves land before its twins.
        let web = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("443"))
        snapshot = try await lab.expectApplied(.add(web, position: .before(3)), seen: snapshot)
        #expect(snapshot.rows.map(\.rule.destinationPort) == ["any", "22", "443", "8080"])
        let simulated = FirewallSimulation.apply(.add(web, position: .before(3)), to: try lab.rulesBeforeLastChange(), ipv6Enabled: true, profiles: [:])
        #expect(simulated == snapshot.rules)

        // Edit that moves the match: the new rule takes the old one's place.
        var moved = device
        moved.target = .ports("8081")
        snapshot = try await lab.expectApplied(.replace(old: device, new: moved, number: 4), seen: snapshot)
        #expect(snapshot.rows.map(\.rule.destinationPort) == ["any", "22", "443", "8081"])

        // Edit in place: only the action and comment change.
        var denied = moved
        denied.action = .deny
        denied.comment = "Tạm khoá"
        snapshot = try await lab.expectApplied(.replace(old: moved, new: denied, number: 4), seen: snapshot)
        #expect(snapshot.rows[3].rule.action == .deny && snapshot.rows[3].rule.comment == "Tạm khoá")

        // An app profile, then its removal.
        let app = FirewallRuleSpec(action: .allow, target: .app("OpenSSH"))
        snapshot = try await lab.expectApplied(.add(app, position: .end), seen: snapshot)
        #expect(snapshot.rows.last?.rule.destinationApp == "OpenSSH")
        snapshot = try await lab.expectApplied(.delete(app, number: snapshot.rows.last!.number), seen: snapshot)

        // An IPv6 network.
        let v6 = FirewallRuleSpec(action: .allow, proto: .udp, target: .ports("51820"), source: "2001:DB8:0:0::/32")
        snapshot = try await lab.expectApplied(.add(v6, position: .end), seen: snapshot)
        #expect(snapshot.rows.last?.rule.source == "2001:db8::/32" && snapshot.rows.last?.families == [.ipv6])

        // Lifting a ban.
        snapshot = try await lab.expectApplied(.unban("203.0.113.50"), seen: snapshot)

        // Undo of the last edit puts the rule back as it was.
        snapshot = try await lab.expectApplied(FirewallChange.replace(old: moved, new: denied, number: 4).inverse!, seen: snapshot)
        #expect(snapshot.rows[3].rule.action == .allow && snapshot.rows[3].rule.comment == "Thiết bị ATC")

        // Clearing a comment: ufw updates the rule in place.
        var plain = moved
        plain.comment = ""
        snapshot = try await lab.expectApplied(.replace(old: moved, new: plain, number: 4), seen: snapshot)
        #expect(snapshot.rows[3].rule.comment == "")
    }

    @Test func refusesToCutOffSSHAndUsesTheSafetyNet() async throws {
        try await FirewallLab.reset()
        let lab = try FirewallLab.makeManager()
        var snapshot = try await lab.manager.snapshot(of: lab.server)
        let ssh = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))

        await #expect(throws: FirewallError.self) {
            _ = try await lab.manager.apply(.delete(ssh, number: 1), on: lab.server, seen: snapshot)
        }
        #expect(try await lab.manager.snapshot(of: lab.server).rules == snapshot.rules)

        // Narrowing SSH to the address this Mac connects from: allowed,
        // through the safety net, confirmed by a second connection.
        var mine = ssh
        mine.source = try #require(snapshot.probe.connection?.client)
        let preview = try FirewallManager.preview(.replace(old: ssh, new: mine, number: 1), on: snapshot)
        #expect(preview.needsSafetyNet && preview.narrowsSSH)
        snapshot = try await lab.expectApplied(.replace(old: ssh, new: mine, number: 1), seen: snapshot)
        #expect(try await FirewallLab.safetyNetLeftovers() == "")

        // The same change with the second connection failing: restored now.
        snapshot = try await lab.expectApplied(.replace(old: mine, new: ssh, number: 1), seen: snapshot)
        let failing = try FirewallLab.makeManager(reconnects: false)
        let outcome = try await failing.manager.apply(.replace(old: ssh, new: mine, number: 1), on: failing.server, seen: snapshot)
        #expect(outcome.kind == .revertedNoReconnect)
        #expect(outcome.snapshot.rules == snapshot.rules)
        #expect(try await FirewallLab.safetyNetLeftovers() == "")

        // Off, then on again through the safety net.
        snapshot = try await lab.expectApplied(.setEnabled(false), seen: snapshot)
        #expect(!snapshot.probe.enabled)
        snapshot = try await lab.expectApplied(.setEnabled(true), seen: snapshot)
        #expect(snapshot.probe.enabled)
        #expect(try await FirewallLab.safetyNetLeftovers() == "")
    }

    @Test func theServersTimerRestoresOnItsOwn() async throws {
        try await FirewallLab.reset()
        let nopass = try await FirewallLab.connect("nopass")
        #expect(try await nopass.runSudo(FirewallSafetyNet.arm(wasEnabled: true, seconds: 2), password: nil).exitCode == 0)
        #expect(try await nopass.runSudo("/usr/sbin/ufw deny 9999/tcp", password: nil).exitCode == 0)
        try await Task.sleep(nanoseconds: 6_000_000_000)
        let rules = try await nopass.runSudo(FirewallCommand.readRules, password: nil).stdout
        #expect(!rules.contains("9999"))
        // The backups are gone, so disarming reports that the timer ran.
        #expect(try await nopass.runSudo(FirewallSafetyNet.disarm, password: nil).exitCode != 0)
        // And the unit name can be used again.
        #expect(try await nopass.runSudo(FirewallSafetyNet.arm(wasEnabled: true, seconds: 60), password: nil).exitCode == 0)
        #expect(try await nopass.runSudo(FirewallSafetyNet.disarm, password: nil).exitCode == 0)
        try await nopass.close()
    }

    /// The sudoers line the tab offers to copy is enough to read, and
    /// nothing more.
    @Test func theSudoersReadLineAllowsReadingOnly() async throws {
        try await FirewallLab.reset()
        let lab = try FirewallLab.makeManager(user: "reader", sudoMode: .passwordless)
        let snapshot = try await lab.manager.snapshot(of: lab.server)
        #expect(snapshot.rows.count == 1 && snapshot.bans?.isEmpty == false)

        let spec = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("8080"))
        let outcome = try await lab.manager.apply(.add(spec, position: .end), on: lab.server, seen: snapshot)
        #expect(outcome.kind == .commandFailed && outcome.output.contains("a password is required"))
        #expect(outcome.snapshot.rules == snapshot.rules)
    }

    @Test func existingSudoActionsUseThePassword() async throws {
        let lab = try FirewallLab.makeManager()
        try lab.repo.addAllowlistEntry(serverId: lab.server.id!, kind: .service, value: "fail2ban")
        let executor = RemoteCommandExecutor(repo: lab.repo)
        let result = try await executor.execute(.serviceRestart(name: "fail2ban"), on: lab.server)
        #expect(result.exitCode == 0)
    }
}

enum FirewallLab {
    static let environment = ProcessInfo.processInfo.environment
    static var configured: Bool {
        environment["SIGNALBAR_FIREWALL_LAB"] != nil && environment["SIGNALBAR_FIREWALL_LAB_KEY"] != nil
    }

    private static var endpoint: (host: String, port: Int) {
        let parts = (environment["SIGNALBAR_FIREWALL_LAB"] ?? "").split(separator: ":")
        return (String(parts.first ?? "127.0.0.1"), Int(parts.last ?? "2222") ?? 2222)
    }

    private static func key() throws -> String {
        try String(contentsOfFile: environment["SIGNALBAR_FIREWALL_LAB_KEY"] ?? "", encoding: .utf8)
    }

    static func connect(_ user: String, credential: SSHAuthCredential? = nil) async throws -> SSHConnection {
        try await SSHCommandRunner.connect(
            host: endpoint.host, port: endpoint.port, username: user,
            credential: try credential ?? .privateKey(pem: key(), passphrase: nil), pinnedHostKeyFingerprint: nil
        )
    }

    /// SSH allowed, ufw on, one address banned.
    static func reset() async throws {
        let root = try await connect("nopass")
        for command in [
            "/usr/sbin/ufw --force reset",
            "/bin/sh -c 'rm -f /etc/ufw/*.rules.20* /etc/ufw/*.signalbar; systemctl stop signalbar-firewall-revert.timer 2>/dev/null; true'",
            "/usr/sbin/ufw allow 22/tcp",
            "/usr/sbin/ufw --force enable",
            "/usr/bin/fail2ban-client set sshd banip 203.0.113.50",
        ] {
            let result = try await root.runSudo(command, password: nil)
            #expect(result.exitCode == 0, "\(command): \(result.stderr)")
        }
        try await root.close()
    }

    /// Backup files or a pending timer the safety net left behind.
    static func safetyNetLeftovers() async throws -> String {
        let root = try await connect("nopass")
        let result = try await root.runSudo("/bin/sh -c 'ls /etc/ufw/*.signalbar 2>/dev/null; systemctl list-timers --no-legend signalbar-firewall-revert.timer 2>/dev/null; true'", password: nil)
        try await root.close()
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Lab {
        let repo: RemoteServerRepository
        let server: RemoteServer
        let manager: FirewallManager

        func expectApplied(_ change: FirewallChange, seen: FirewallSnapshot, sourceLocation: SourceLocation = #_sourceLocation) async throws -> FirewallSnapshot {
            let outcome = try await manager.apply(change, on: server, seen: seen)
            #expect(outcome.kind == .applied, "\(change.logName): \(outcome.output)", sourceLocation: sourceLocation)
            return outcome.snapshot
        }

        /// The rules before the most recent change, from its audit log entry.
        func rulesBeforeLastChange() throws -> [FirewallRule] {
            let entry = try #require(try repo.recentLog(serverId: server.id!).first { $0.paramsJSON != nil })
            struct Parameters: Decodable { var before: [FirewallRule] }
            return try JSONDecoder().decode(Parameters.self, from: Data(entry.paramsJSON!.utf8)).before
        }
    }

    static func makeManager(user: String = "deploy", sudoMode: RemoteSudoMode = .password, reconnects: Bool = true) throws -> Lab {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: InMemoryKeychainStore())
        var server = try repo.add(NewRemoteServerInput(
            name: "Lab", host: endpoint.host, port: endpoint.port, username: user,
            credential: .privateKey(pem: try key(), passphrase: nil), sudoMode: sudoMode
        ))
        server.firewallAccess = .manage
        server = try repo.update(server)
        if sudoMode == .password { try repo.setSudoPassword("labpass", for: server) }

        let opened = Counter()
        let manager = FirewallManager(repo: repo, openSession: { server, credential in
            if !reconnects, opened.next() > 1 { throw SSHCommandRunnerError.connectionFailed("blocked for the test") }
            return try await SSHCommandRunner.connect(
                host: server.host, port: server.port, username: server.username,
                credential: credential, pinnedHostKeyFingerprint: nil
            )
        })
        return Lab(repo: repo, server: server, manager: manager)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }
}
