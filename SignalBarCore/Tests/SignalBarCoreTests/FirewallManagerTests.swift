import Foundation
import GRDB
import Testing
@testable import SignalBarCore

@Suite struct FirewallManagerTests {
    typealias Answers = [Result<SSHCommandResult, any Error>]

    private struct Setup {
        let repo: RemoteServerRepository
        let server: RemoteServer
        let keychain: InMemoryKeychainStore
        let dbQueue: DatabaseQueue
    }

    private func setup(access: FirewallAccess = .manage, sudo: RemoteSudoMode = .password) throws -> Setup {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let keychain = InMemoryKeychainStore()
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: keychain)
        var server = try repo.add(NewRemoteServerInput(name: "Lab", host: "127.0.0.1", port: 1, username: "deploy", credential: .password("login")))
        server.firewallAccess = access
        server.sudoMode = sudo
        server = try repo.update(server)
        try repo.setSudoPassword("sudo-secret", for: server)
        return Setup(repo: repo, server: server, keychain: keychain, dbQueue: app.dbQueue)
    }

    /// Hands out the given sessions in order, then fails like an
    /// unreachable server.
    private final class Sessions: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [RecordingSSHSession]
        private(set) var opened = 0

        init(_ sessions: [RecordingSSHSession]) { queue = sessions }

        func next() throws -> RecordingSSHSession {
            try lock.withLock {
                opened += 1
                guard !queue.isEmpty else { throw SSHCommandRunnerError.connectionFailed("timed out") }
                return queue.removeFirst()
            }
        }
    }

    private func manager(_ setup: Setup, _ sessions: Sessions) -> FirewallManager {
        FirewallManager(repo: setup.repo, openSession: { _, _ in try sessions.next() })
    }

    private func commands(_ session: RecordingSSHSession) -> [String] {
        session.log.filter { $0 != "close" }
    }

    /// A copy of the server from before its first connection still gets
    /// the host key recorded then, for the next read and for the check
    /// that a new connection gets in.
    @Test func aStaleServerCopyStillUsesThePinnedHostKey() async throws {
        let setup = try setup()
        #expect(setup.server.hostKeyFingerprint == nil)
        let pins = PinLog()
        let sessions = Sessions([
            RecordingSSHSession(fingerprint: "first", results: FirewallFixtures.read(rules: FirewallFixtures.rulesFiles)),
            RecordingSSHSession(fingerprint: "other", results: FirewallFixtures.read(rules: FirewallFixtures.rulesFiles)),
        ])
        let manager = FirewallManager(repo: setup.repo, openSession: { server, _ in
            pins.append(server.hostKeyFingerprint)
            return try sessions.next()
        })
        _ = try await manager.snapshot(of: setup.server)
        _ = try await manager.snapshot(of: setup.server)
        #expect(pins.values == [nil, "first"])
        #expect(try setup.repo.get(id: setup.server.id!)?.hostKeyFingerprint == "first")
    }

    private final class PinLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String?] = []
        var values: [String?] { lock.withLock { stored } }
        func append(_ value: String?) { lock.withLock { stored.append(value) } }
    }

    @Test func readsOverOneSessionWithTheStoredSudoPassword() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: FirewallFixtures.read(rules: FirewallFixtures.rulesFiles))
        let snapshot = try await manager(setup, Sessions([session])).snapshot(of: setup.server)

        #expect(snapshot.rows.count == 11)
        #expect(snapshot.bans?.first?.addresses == ["203.0.113.50", "198.51.100.9"])
        #expect(snapshot.reachability.verdict == .allowed)
        #expect(snapshot.sshRowNumber == 1)
        #expect(commands(session) == [
            "run:\(FirewallProbe.command)",
            "sudo(password):/usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules",
            "sudo(password):/usr/bin/fail2ban-client banned",
        ])
        #expect(session.log.last == "close")
        let state = try FirewallStateRepository(dbQueue: setup.dbQueue).state(serverId: setup.server.id!)
        #expect(state?.rules == snapshot.rules)
        #expect(state?.rulesStamp == "1796913113 3477 1796913113 2762")
    }

    @Test func passwordlessSudoSendsNoPassword() async throws {
        let setup = try setup(sudo: .passwordless)
        let session = RecordingSSHSession(results: FirewallFixtures.read())
        _ = try await manager(setup, Sessions([session])).snapshot(of: setup.server)
        #expect(commands(session)[1] == "sudo:/usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules")
    }

    @Test func aRejectedPasswordIsForgotten() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: [FirewallFixtures.ok(FirewallFixtures.probe()), .failure(SudoError.passwordRejected)])
        await #expect(throws: SudoError.passwordRejected) {
            try await manager(setup, Sessions([session])).snapshot(of: setup.server)
        }
        #expect(!setup.repo.hasSudoPassword(for: setup.server))
        await #expect(throws: SudoError.passwordMissing) {
            try await manager(setup, Sessions([RecordingSSHSession(results: FirewallFixtures.read())])).snapshot(of: setup.server)
        }
    }

    @Test func aMissingPasswordStopsBeforeSudo() async throws {
        let setup = try setup()
        try setup.repo.deleteSudoPassword(for: setup.server)
        let session = RecordingSSHSession(results: FirewallFixtures.read())
        await #expect(throws: SudoError.passwordMissing) {
            try await manager(setup, Sessions([session])).snapshot(of: setup.server)
        }
        #expect(commands(session) == ["run:\(FirewallProbe.command)"])
    }

    @Test func accessLevelsAreEnforced() async throws {
        let off = try setup(access: .off)
        await #expect(throws: FirewallError.accessOff) {
            try await manager(off, Sessions([])).snapshot(of: off.server)
        }
        let read = try setup(access: .read)
        await #expect(throws: FirewallError.readOnly) {
            try await manager(read, Sessions([])).apply(.setEnabled(false), on: read.server, seen: FirewallFixtures.snapshot())
        }
    }

    @Test func aServerWithoutUfwNeedsNoSudo() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: [FirewallFixtures.ok("ssh=198.51.100.20 1 192.0.2.10 22\nhas=firewall-cmd\n--apps--\n")])
        let snapshot = try await manager(setup, Sessions([session])).snapshot(of: setup.server)
        #expect(!snapshot.probe.hasUFW && snapshot.probe.hasFirewalld)
        #expect(commands(session).count == 1)
    }

    @Test func unreadableRulesAreAnError() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: [FirewallFixtures.ok(FirewallFixtures.probe()), FirewallFixtures.failed("deploy is not in the sudoers file.")])
        await #expect(throws: FirewallError.readFailed("deploy is not in the sudoers file.")) {
            try await manager(setup, Sessions([session])).snapshot(of: setup.server)
        }
    }

    @Test func fail2banNotRunningIsShownNotThrown() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: [
            FirewallFixtures.ok(FirewallFixtures.probe()), FirewallFixtures.ok(FirewallFixtures.simpleRules),
            FirewallFixtures.failed("ERROR   Failed to access socket path: /var/run/fail2ban/fail2ban.sock. Is fail2ban running?", exitCode: 255),
        ])
        let snapshot = try await manager(setup, Sessions([session])).snapshot(of: setup.server)
        #expect(snapshot.bans == [])
        #expect(snapshot.bansError?.contains("Is fail2ban running?") == true)
    }

    @Test func aPlainChangeReadsRunsAndReadsAgain() async throws {
        let setup = try setup()
        let added = FirewallFixtures.simpleRules.replacingOccurrences(
            of: "### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in\n",
            with: "### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in\n### tuple ### allow tcp 8080 0.0.0.0/0 any 0.0.0.0/0 in comment=576562\n"
        )
        let session = RecordingSSHSession(results: FirewallFixtures.read() + [FirewallFixtures.ok("Rule added\nRule added (v6)\n")] + FirewallFixtures.read(rules: added))
        let sessions = Sessions([session])
        let spec = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("8080"), comment: "Web")
        let outcome = try await manager(setup, sessions).apply(.add(spec, position: .end), on: setup.server, seen: FirewallFixtures.snapshot())

        #expect(outcome.kind == .applied)
        #expect(sessions.opened == 1)
        #expect(commands(session)[3] == "sudo(password):/usr/sbin/ufw allow proto tcp from any to any port 8080 comment 'Web'")
        #expect(commands(session).count == 7)
        let log = try setup.repo.recentLog(serverId: setup.server.id!)
        #expect(log.first?.action == "firewallAdd(allow 8080/tcp from any)")
        #expect(log.first?.exitCode == 0)
        #expect(log.first?.paramsJSON?.contains("\"before\"") == true)
    }

    @Test func refusesWhenTheServerChangedSinceTheUserLooked() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: FirewallFixtures.read(rules: FirewallFixtures.rulesFiles))
        await #expect(throws: FirewallError.changedOnServer) {
            try await manager(setup, Sessions([session])).apply(.setEnabled(false), on: setup.server, seen: FirewallFixtures.snapshot())
        }
        #expect(!commands(session).contains { $0.contains("ufw --force") })
    }

    @Test func refusesALockoutWithoutRunningAnything() async throws {
        let setup = try setup()
        let session = RecordingSSHSession(results: FirewallFixtures.read())
        let ssh = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))
        await #expect(throws: FirewallError.wouldLockOut(nil)) {
            try await manager(setup, Sessions([session])).apply(.delete(ssh, number: 1), on: setup.server, seen: FirewallFixtures.snapshot())
        }
        #expect(commands(session).count == 3)
    }

    @Test func aRiskyChangeIsConfirmedFromASecondConnection() async throws {
        let setup = try setup()
        let ssh = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))
        var limited = ssh
        limited.action = .limit
        let after = FirewallFixtures.simpleRules.replacingOccurrences(of: "allow tcp 22", with: "limit tcp 22")
        let first = RecordingSSHSession(results: FirewallFixtures.read()
            + [FirewallFixtures.ok(), FirewallFixtures.ok("Rule updated\nRule updated (v6)\n")]
            + FirewallFixtures.read(rules: after) + [FirewallFixtures.ok()])
        let second = RecordingSSHSession()
        let sessions = Sessions([first, second])

        let outcome = try await manager(setup, sessions).apply(.replace(old: ssh, new: limited, number: 1), on: setup.server, seen: FirewallFixtures.snapshot())

        #expect(outcome.kind == .applied)
        #expect(sessions.opened == 2)
        let sent = commands(first)
        #expect(sent[3] == "sudo(password):" + FirewallSafetyNet.arm(wasEnabled: true, seconds: 120))
        #expect(sent[4] == "sudo(password):/usr/sbin/ufw limit proto tcp from any to any port 22")
        #expect(sent.last == "sudo(password):" + FirewallSafetyNet.disarm)
        #expect(second.log == ["close"])
    }

    @Test func noSecondConnectionMeansRestoreNow() async throws {
        let setup = try setup()
        let off = FirewallFixtures.snapshot(enabled: false)
        let first = RecordingSSHSession(results: FirewallFixtures.read(enabled: false)
            + [FirewallFixtures.ok(), FirewallFixtures.ok("Firewall is active and enabled on system startup\n")]
            + FirewallFixtures.read() + [FirewallFixtures.ok()] + FirewallFixtures.read(enabled: false))
        let sessions = Sessions([first])

        let outcome = try await manager(setup, sessions).apply(.setEnabled(true), on: setup.server, seen: off)

        #expect(outcome.kind == .revertedNoReconnect)
        #expect(!outcome.snapshot.probe.enabled)
        let sent = commands(first)
        #expect(sent[3] == "sudo(password):" + FirewallSafetyNet.arm(wasEnabled: false, seconds: 120))
        #expect(sent[4] == "sudo(password):/usr/sbin/ufw --force enable")
        #expect(sent[8] == "sudo(password):" + FirewallSafetyNet.revertNow(wasEnabled: false))
    }

    @Test func aTimerThatAlreadyRanIsReported() async throws {
        let setup = try setup()
        let first = RecordingSSHSession(results: FirewallFixtures.read(enabled: false)
            + [FirewallFixtures.ok(), FirewallFixtures.ok()]
            + FirewallFixtures.read() + [FirewallFixtures.failed("")] + FirewallFixtures.read(enabled: false))
        let outcome = try await manager(setup, Sessions([first, RecordingSSHSession()]))
            .apply(.setEnabled(true), on: setup.server, seen: FirewallFixtures.snapshot(enabled: false))
        #expect(outcome.kind == .revertedByTimer)
    }

    @Test func rulesThatTurnOutToBlockSSHAreUndoneOnTheOpenSession() async throws {
        let setup = try setup()
        // The simulation sees nothing wrong with closing 443, but the rules
        // read back (someone else's change in between, say) shut SSH out.
        let blocking = """
            :ufw-user-input - [0:0]
            ### tuple ### deny any any 0.0.0.0/0 any 198.51.100.0/24 in
            ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in
            """
        let web = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("443"))
        let first = RecordingSSHSession(results: FirewallFixtures.read()
            + [FirewallFixtures.ok("Rule deleted\n")] + FirewallFixtures.read(rules: blocking)
            + [FirewallFixtures.ok()] + FirewallFixtures.read())
        let outcome = try await manager(setup, Sessions([first])).apply(.delete(web, number: 2), on: setup.server, seen: FirewallFixtures.snapshot())
        #expect(outcome.kind == .undoneLockout)
        #expect(commands(first)[7] == "sudo(password):/usr/sbin/ufw insert 2 allow proto tcp from any to any port 443")
    }

    @Test func noSystemdRunMeansNoSafetyNet() async throws {
        let setup = try setup()
        let ssh = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))
        var limited = ssh
        limited.action = .limit
        let after = FirewallFixtures.simpleRules.replacingOccurrences(of: "allow tcp 22", with: "limit tcp 22")
        let first = RecordingSSHSession(results: FirewallFixtures.read(systemdRun: false) + [FirewallFixtures.ok()] + FirewallFixtures.read(rules: after, systemdRun: false))
        let sessions = Sessions([first])
        var seen = FirewallFixtures.snapshot()
        seen.probe.hasSystemdRun = false
        let outcome = try await manager(setup, sessions).apply(.replace(old: ssh, new: limited, number: 1), on: setup.server, seen: seen)
        #expect(outcome.kind == .applied)
        #expect(sessions.opened == 1)
        #expect(!commands(first).contains { $0.contains("--on-active") })
    }

    @Test func aFailedCommandIsReported() async throws {
        let setup = try setup()
        let first = RecordingSSHSession(results: FirewallFixtures.read() + [FirewallFixtures.failed("ERROR: Could not find a profile matching 'X'")] + FirewallFixtures.read())
        let outcome = try await manager(setup, Sessions([first])).apply(.unban("203.0.113.50"), on: setup.server, seen: FirewallFixtures.snapshot())
        #expect(outcome.kind == .commandFailed)
        #expect(outcome.output.contains("Could not find"))
        #expect(try setup.repo.recentLog(serverId: setup.server.id!).first?.exitCode == 1)
    }

    @Test func showsChecksTheRulesReadBack() {
        let snapshot = FirewallFixtures.snapshot()
        let ssh = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))
        #expect(FirewallManager.shows(.add(ssh, position: .end), in: snapshot))
        #expect(!FirewallManager.shows(.delete(ssh, number: 1), in: snapshot))
        var commented = ssh
        commented.comment = "x"
        #expect(!FirewallManager.shows(.add(commented, position: .end), in: snapshot))
        #expect(FirewallManager.shows(.setEnabled(true), in: snapshot))
        #expect(!FirewallManager.shows(.unban("203.0.113.50"), in: snapshot))
        #expect(FirewallManager.shows(.unban("203.0.113.51"), in: snapshot))
    }
}

@Suite struct RemoteSudoModeTests {
    @Test func existingSudoActionsFollowTheServersSudoMode() async throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: InMemoryKeychainStore())
        var server = try repo.add(NewRemoteServerInput(name: "Lab", host: "127.0.0.1", port: 1, username: "deploy", credential: .password("login")))
        try repo.addAllowlistEntry(serverId: server.id!, kind: .service, value: "nginx")

        let plain = RecordingSSHSession()
        _ = try await RemoteCommandExecutor(repo: repo, openSession: { _, _ in plain }).execute(.serviceRestart(name: "nginx"), on: server)
        #expect(plain.log.first == "sudo:systemctl restart nginx")

        server.sudoMode = .password
        server = try repo.update(server)
        try repo.setSudoPassword("sudo-secret", for: server)
        let withPassword = RecordingSSHSession()
        _ = try await RemoteCommandExecutor(repo: repo, openSession: { _, _ in withPassword }).execute(.serviceRestart(name: "nginx"), on: server)
        #expect(withPassword.log.first == "sudo(password):systemctl restart nginx")

        let status = RecordingSSHSession()
        _ = try await RemoteCommandExecutor(repo: repo, openSession: { _, _ in status }).execute(.serviceStatus(name: "nginx"), on: server)
        #expect(status.log.first == "run:systemctl is-active nginx")
    }

    @Test func migrationDefaultsLeaveExistingServersUnchanged() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: InMemoryKeychainStore())
        let server = try repo.addWithoutCredential(name: "Old", host: "192.0.2.1", username: "root", authMethod: .password)
        let read = try repo.get(id: server.id!)
        #expect(read?.sudoMode == .passwordless)
        #expect(read?.firewallAccess == .off)
        #expect(read?.firewallWatch == false)
    }

    @Test func aNewServerKeepsItsSudoMode() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: InMemoryKeychainStore())
        let server = try repo.add(NewRemoteServerInput(name: "Lab", host: "192.0.2.1", username: "deploy", credential: .password("login"), sudoMode: .password))
        #expect(try repo.get(id: server.id!)?.sudoMode == .password)
    }

    @Test func theSudoersReadLineNamesExactCommands() {
        #expect(FirewallCommand.sudoersReadLine(user: "deploy")
            == "deploy ALL=(root) NOPASSWD: /usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules, /usr/bin/fail2ban-client banned")
    }

    @Test func deletingAServerRemovesItsSudoPassword() throws {
        let app = try AppDatabase(inMemory: DatabaseQueue())
        let keychain = InMemoryKeychainStore()
        let repo = RemoteServerRepository(dbQueue: app.dbQueue, keychain: keychain)
        let server = try repo.add(NewRemoteServerInput(name: "Lab", host: "127.0.0.1", username: "deploy", credential: .password("login")))
        try repo.setSudoPassword("sudo-secret", for: server)
        try repo.delete(id: server.id!)
        #expect(throws: KeychainStoreError.notFound) { try keychain.readForStatusCheck(ref: server.keychainRef, kind: .sudoPassword) }
    }
}
