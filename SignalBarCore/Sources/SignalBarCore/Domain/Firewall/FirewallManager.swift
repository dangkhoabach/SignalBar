import Foundation

public enum FirewallError: Error, Equatable, Sendable {
    /// The Firewall tab hasn't been turned on for this server.
    case accessOff
    /// The server is set to read-only access.
    case readOnly
    case readFailed(String)
    /// The rules on the server aren't the ones the user was looking at.
    case changedOnServer
    /// The change would stop new SSH connections from this Mac.
    case wouldLockOut(FirewallRule?)
    case invalid(FirewallSpecProblem)
    case invalidPosition
    case unknownBan
    case safetyNetFailed(String)
}

extension FirewallError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .accessOff: "The Firewall tab is off for this server."
        case .readOnly: "This server's firewall is set to read-only in SignalBar."
        case .readFailed(let detail): "Couldn't read the firewall rules: \(detail)"
        case .changedOnServer: "The rules on the server changed since they were shown. Look at them again before changing anything."
        case .wouldLockOut: "This would block new SSH connections from this Mac, so it wasn't done."
        case .invalid(let problem): problem.localizedDescription
        case .invalidPosition: "That position isn't in the rule list any more."
        case .unknownBan: "That address isn't banned any more."
        case .safetyNetFailed(let detail): "Couldn't set up the automatic restore, so nothing was changed: \(detail)"
        }
    }
}

/// What a change will do, worked out before it runs.
public struct FirewallChangePreview: Equatable, Sendable {
    /// The change as it will be sent: validated and normalized.
    public var change: FirewallChange
    /// Whether a new SSH connection from this Mac gets in, now and after.
    public var before: FirewallReachability.Result
    public var after: FirewallReachability.Result
    /// The change can affect SSH from this Mac, so the server is told to
    /// restore its rules unless SignalBar can still connect afterwards.
    public var needsSafetyNet: Bool
    /// SSH from this Mac will depend on a rule for one address or network:
    /// a new address at the provider would leave it out.
    public var narrowsSSH: Bool
}

public struct FirewallApplyOutcome: Sendable {
    public enum Kind: Equatable, Sendable {
        case applied
        /// The commands succeeded but the rules read back don't show the
        /// change the way it was expected.
        case notAsExpected
        case commandFailed
        /// The rules read back would block new SSH connections from this
        /// Mac, so the change was undone over the session still open.
        case undoneLockout
        /// SignalBar couldn't open a new connection after the change, so it
        /// restored the previous rules.
        case revertedNoReconnect
        /// The server's own timer restored the previous rules before
        /// SignalBar confirmed the change.
        case revertedByTimer
    }

    public var kind: Kind
    public var change: FirewallChange
    public var snapshot: FirewallSnapshot
    /// What the commands printed, for the result message.
    public var output: String
}

/// Reads and changes a server's ufw and fail2ban over SSH.
///
/// Like `RemoteCommandExecutor`, this is the only place firewall commands
/// are built and sent, and only from a `FirewallChange` or fixed text. A
/// change is made on one session that first reads the rules again, refuses
/// if they differ from what the user saw or if new SSH connections from
/// this Mac would be blocked, then reads them once more afterwards.
public struct FirewallManager: Sendable {
    typealias Connector = @Sendable (RemoteServer, SSHAuthCredential) async throws -> any SSHSession

    /// How long the server waits for SignalBar to confirm a risky change
    /// before restoring the previous rules on its own.
    static let safetyNetSeconds = 120

    private let repo: RemoteServerRepository
    private let stateRepo: FirewallStateRepository
    private let openSession: Connector

    public init(repo: RemoteServerRepository) {
        self.init(repo: repo, openSession: { server, credential in
            try await SSHCommandRunner.connect(
                host: server.host, port: server.port, username: server.username,
                credential: credential, pinnedHostKeyFingerprint: server.hostKeyFingerprint
            )
        })
    }

    init(repo: RemoteServerRepository, openSession: @escaping Connector) {
        self.repo = repo
        self.stateRepo = FirewallStateRepository(dbQueue: repo.dbQueue)
        self.openSession = openSession
    }

    // MARK: - Reading

    public func snapshot(of server: RemoteServer) async throws -> FirewallSnapshot {
        let serverId = try requireAccess(server, toChange: false)
        let session = try await connect(server, serverId: serverId, action: "firewallRead")
        do {
            let snapshot = try await read(on: session, server: server)
            try? await session.close()
            try? repo.logCommand(serverId: serverId, action: "firewallRead", exitCode: 0, outputExcerpt: nil)
            if snapshot.probe.hasUFW { try? stateRepo.save(snapshot, serverId: serverId) }
            return snapshot
        } catch {
            try? await session.close()
            try? repo.logCommand(serverId: serverId, action: "firewallRead", exitCode: nil, outputExcerpt: Self.excerpt(error))
            throw error
        }
    }

    /// The part that needs no sudo, for the background watch.
    public func probe(of server: RemoteServer) async throws -> FirewallProbe {
        let serverId = try requireAccess(server, toChange: false)
        let session = try await connect(server, serverId: serverId, action: "firewallWatch", mutating: false)
        do {
            let probe = FirewallProbe.parse(try await session.run(FirewallProbe.command).stdout)
            try? await session.close()
            return probe
        } catch {
            try? await session.close()
            try? repo.logCommand(serverId: serverId, action: "firewallWatch", exitCode: nil, outputExcerpt: Self.excerpt(error))
            throw error
        }
    }

    private func read(on session: any SSHSession, server: RemoteServer) async throws -> FirewallSnapshot {
        let probe = FirewallProbe.parse(try await session.run(FirewallProbe.command).stdout)
        var snapshot = FirewallSnapshot(probe: probe, rules: [], skippedLines: 0, bans: nil, bansError: nil, readAt: Date())
        guard probe.hasUFW else { return snapshot }

        let rules = try await repo.runSudo(FirewallCommand.readRules, on: session, for: server)
        guard rules.stdout.contains(":ufw-user-input") || rules.stdout.contains(":ufw6-user-input") else {
            let detail = rules.stderr.isEmpty ? rules.stdout : rules.stderr
            throw FirewallError.readFailed(detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let parsed = UFWRulesParser.parse(rules.stdout)
        snapshot.rules = parsed.rules
        snapshot.skippedLines = parsed.skippedLines

        if probe.hasFail2ban {
            let bans = try await repo.runSudo(FirewallCommand.readBans, on: session, for: server)
            if bans.succeeded, let parsed = FirewallBan.parse(bans.stdout) {
                snapshot.bans = parsed
            } else {
                snapshot.bans = []
                let detail = bans.stderr.isEmpty ? bans.stdout : bans.stderr
                snapshot.bansError = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return snapshot
    }

    // MARK: - Preview

    /// Checks a change against the rules in `snapshot` without touching the
    /// server: validates it, and works out what it does to SSH from this Mac.
    public static func preview(_ change: FirewallChange, on snapshot: FirewallSnapshot) throws(FirewallError) -> FirewallChangePreview {
        let change = try validated(change, on: snapshot)
        let connection = snapshot.probe.connection
        let rulesAfter = FirewallSimulation.apply(
            change, to: snapshot.rules, ipv6Enabled: snapshot.probe.ipv6, profiles: snapshot.profilesByName
        )
        var enabledAfter = snapshot.probe.enabled
        if case .setEnabled(let enabled) = change { enabledAfter = enabled }

        let before = snapshot.reachability
        let after = FirewallReachability.evaluate(
            rules: rulesAfter, defaultIncoming: snapshot.probe.defaultIncoming, enabled: enabledAfter, connection: connection
        )
        // Refused only when the rules explained the current connection and
        // won't any more; when they never did, something outside them is
        // letting SSH in, and the change goes ahead with the safety net.
        if after.verdict == .blocked, before.verdict != .blocked {
            throw .wouldLockOut(after.rule)
        }

        var needsSafetyNet = false
        switch change {
        case .unban, .setEnabled(false):
            break
        default:
            let touched = Set(snapshot.rules).symmetricDifference(rulesAfter)
            let enabling = enabledAfter && !snapshot.probe.enabled
            needsSafetyNet = enabledAfter && (
                enabling || before.verdict != .allowed || after.verdict != .allowed
                    || touched.contains { FirewallReachability.isRelevant($0, to: connection) }
            )
        }
        let narrows = after.verdict == .allowed && after.rule.map { !$0.sourceIsAny } == true
            && before.rule.map { !$0.sourceIsAny } != true
        return FirewallChangePreview(change: change, before: before, after: after, needsSafetyNet: needsSafetyNet, narrowsSSH: narrows)
    }

    private static func validated(_ change: FirewallChange, on snapshot: FirewallSnapshot) throws(FirewallError) -> FirewallChange {
        let profiles = snapshot.probe.profiles.map(\.name)
        let positions = 1...max(1, snapshot.rules.count)
        do {
            switch change {
            case .add(let spec, let position):
                if case .before(let number) = position, !positions.contains(number) { throw FirewallError.invalidPosition }
                return .add(try spec.validated(appProfiles: profiles), position: position)
            case .delete(let spec, let number):
                return .delete(try existing(spec, profiles: profiles), number: number)
            case .replace(let old, let new, let number):
                guard positions.contains(number) else { throw FirewallError.invalidPosition }
                return .replace(old: try existing(old, profiles: profiles), new: try new.validated(appProfiles: profiles), number: number)
            case .setEnabled:
                return change
            case .unban(let text):
                guard let address = FirewallAddress(text), !address.canonical.contains("/"),
                      snapshot.bans?.contains(where: { $0.addresses.contains(text) }) == true
                else { throw FirewallError.unknownBan }
                return .unban(address.canonical)
            }
        } catch let problem as FirewallSpecProblem {
            throw .invalid(problem)
        } catch let error as FirewallError {
            throw error
        } catch {
            throw .invalidPosition
        }
    }

    /// A spec taken from a rule on the server, about to be deleted or
    /// replaced. Its comment isn't part of the delete command, so only the
    /// matching fields are checked; the comment is kept for an undo.
    private static func existing(_ spec: FirewallRuleSpec, profiles: [String]) throws -> FirewallRuleSpec {
        var stripped = spec
        stripped.comment = ""
        var checked = try stripped.validated(appProfiles: profiles)
        checked.comment = spec.comment
        return checked
    }

    // MARK: - Applying

    /// Makes `change` on `server`, provided its rules are still the ones in
    /// `seen`, and returns the firewall as it is afterwards.
    public func apply(_ change: FirewallChange, on server: RemoteServer, seen: FirewallSnapshot) async throws -> FirewallApplyOutcome {
        let serverId = try requireAccess(server, toChange: true)
        let session = try await connect(server, serverId: serverId, action: change.logName)
        do {
            let current = try await read(on: session, server: server)
            guard current.rules == seen.rules, current.probe.enabled == seen.probe.enabled else {
                throw FirewallError.changedOnServer
            }
            let preview = try Self.preview(change, on: current)
            let wasEnabled = current.probe.enabled

            var armed = false
            if preview.needsSafetyNet, current.probe.hasSystemdRun {
                let arm = try await repo.runSudo(FirewallSafetyNet.arm(wasEnabled: wasEnabled, seconds: Self.safetyNetSeconds), on: session, for: server)
                guard arm.succeeded else { throw FirewallError.safetyNetFailed(arm.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
                armed = true
            }

            var output = ""
            var failed = false
            for command in preview.change.commands {
                let result = try await repo.runSudo(command, on: session, for: server)
                output += result.stdout + result.stderr
                if !result.succeeded {
                    failed = true
                    break
                }
            }

            var after = try await read(on: session, server: server)
            var kind: FirewallApplyOutcome.Kind = failed ? .commandFailed : (Self.shows(preview.change, in: after) ? .applied : .notAsExpected)

            // The rules as they really are now, judged the same way: if they
            // shut this Mac out, put things back while this session, which
            // the firewall still lets through, is open.
            if current.reachability.verdict == .allowed, after.reachability.verdict == .blocked {
                if armed {
                    _ = try await repo.runSudo(FirewallSafetyNet.revertNow(wasEnabled: wasEnabled), on: session, for: server)
                    armed = false
                } else if let inverse = preview.change.inverse {
                    for command in inverse.commands {
                        _ = try await repo.runSudo(command, on: session, for: server)
                    }
                }
                after = try await read(on: session, server: server)
                kind = .undoneLockout
            }

            if armed {
                if await canReconnect(server) {
                    let disarm = try await repo.runSudo(FirewallSafetyNet.disarm, on: session, for: server)
                    if !disarm.succeeded {
                        after = try await read(on: session, server: server)
                        kind = .revertedByTimer
                    }
                } else {
                    _ = try await repo.runSudo(FirewallSafetyNet.revertNow(wasEnabled: wasEnabled), on: session, for: server)
                    after = try await read(on: session, server: server)
                    kind = .revertedNoReconnect
                }
            }

            try? await session.close()
            try? repo.logCommand(
                serverId: serverId, action: preview.change.logName,
                paramsJSON: Self.logParameters(change: preview.change, before: current.rules, after: after.rules),
                exitCode: kind == .applied ? 0 : 1,
                outputExcerpt: String((Self.describe(kind) + output).prefix(500))
            )
            try? stateRepo.save(after, serverId: serverId)
            return FirewallApplyOutcome(kind: kind, change: preview.change, snapshot: after, output: output)
        } catch {
            try? await session.close()
            try? repo.logCommand(serverId: serverId, action: change.logName, exitCode: nil, outputExcerpt: Self.excerpt(error))
            throw error
        }
    }

    /// Whether the rules read back carry the change.
    static func shows(_ change: FirewallChange, in snapshot: FirewallSnapshot) -> Bool {
        let rules = snapshot.rules
        switch change {
        case .add(let spec, _):
            return rules.contains { spec.matches($0) }
        case .delete(let spec, _):
            return !rules.contains { spec.matchesPosition(of: $0) && $0.action == spec.action }
        case .replace(let old, let new, _):
            let oldGone = change.updatesInPlace || !rules.contains { old.matchesPosition(of: $0) && $0.action == old.action }
            return rules.contains { new.matches($0) } && oldGone
        case .setEnabled(let enabled):
            return snapshot.probe.enabled == enabled
        case .unban(let address):
            return !(snapshot.bans ?? []).contains { $0.addresses.contains(address) }
        }
    }

    /// A second, separate connection: the proof that new connections still
    /// get through, which the first session, already open, can't give.
    private func canReconnect(_ server: RemoteServer) async -> Bool {
        let server = pinned(server)
        guard let credential = try? repo.credential(for: server, forMutatingAction: false),
              let session = try? await openSession(server, credential)
        else { return false }
        try? await session.close()
        return true
    }

    // MARK: - Shared

    private func requireAccess(_ server: RemoteServer, toChange: Bool) throws -> Int64 {
        guard let id = server.id else { throw RemoteCommandExecutorError.serverNotSaved }
        switch server.firewallAccess {
        case .off: throw FirewallError.accessOff
        case .read where toChange: throw FirewallError.readOnly
        default: return id
        }
    }

    /// `server` with the host key recorded since it was read, if it had
    /// none: a copy held by a view from before the first connection must
    /// not make every later one accept whatever key it is shown.
    private func pinned(_ server: RemoteServer) -> RemoteServer {
        guard server.hostKeyFingerprint == nil, let id = server.id,
              let stored = try? repo.get(id: id)?.hostKeyFingerprint else { return server }
        var server = server
        server.hostKeyFingerprint = stored
        return server
    }

    private func connect(_ server: RemoteServer, serverId: Int64, action: String, mutating: Bool = true) async throws -> any SSHSession {
        let server = pinned(server)
        do {
            let credential = try repo.credential(for: server, forMutatingAction: mutating)
            let session = try await openSession(server, credential)
            if server.hostKeyFingerprint == nil {
                do {
                    try repo.recordHostKeyFingerprint(id: serverId, fingerprint: session.hostKeyFingerprint)
                } catch {
                    try? await session.close()
                    throw error
                }
            }
            return session
        } catch {
            try? repo.logCommand(serverId: serverId, action: action, exitCode: nil, outputExcerpt: Self.excerpt(error))
            throw error
        }
    }

    private static func excerpt(_ error: any Error) -> String {
        String(error.localizedDescription.prefix(500))
    }

    private static func describe(_ kind: FirewallApplyOutcome.Kind) -> String {
        switch kind {
        case .applied: ""
        case .notAsExpected: "Rules read back don't show the change. "
        case .commandFailed: "A command failed. "
        case .undoneLockout: "Undone: it blocked new SSH connections from this Mac. "
        case .revertedNoReconnect: "Restored: SignalBar couldn't connect again afterwards. "
        case .revertedByTimer: "Restored by the server's timer. "
        }
    }

    private struct LogParameters: Encodable {
        var change: FirewallChange
        var before: [FirewallRule]
        var after: [FirewallRule]
    }

    private static func logParameters(change: FirewallChange, before: [FirewallRule], after: [FirewallRule]) -> String? {
        guard let data = try? JSONEncoder().encode(LogParameters(change: change, before: before, after: after)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The server-side way back for a change that can affect SSH from this Mac.
///
/// Before the change, the two rule files are copied and a transient systemd
/// timer is started that, unless stopped, copies them back and reloads ufw
/// (or turns ufw off again, if it was off). SignalBar stops the timer once
/// a fresh connection gets through. Every command is fixed text: nothing
/// from the user reaches it.
enum FirewallSafetyNet {
    static let unit = "signalbar-firewall-revert"
    private static let backups = "/etc/ufw/user.rules.signalbar /etc/ufw/user6.rules.signalbar"

    /// Both files or neither: a restore that found one backup missing
    /// leaves the rules alone rather than reloading half of them.
    private static func restore(wasEnabled: Bool) -> String {
        "cp -p /etc/ufw/user.rules.signalbar /etc/ufw/user.rules && cp -p /etc/ufw/user6.rules.signalbar /etc/ufw/user6.rules && "
            + "rm -f \(backups) && " + (wasEnabled ? "/usr/sbin/ufw reload" : "/usr/sbin/ufw --force disable")
    }

    /// `AccuracySec=1s`: a systemd timer otherwise fires up to a minute
    /// late, which here is a minute more without SSH.
    static func arm(wasEnabled: Bool, seconds: Int) -> String {
        "/bin/sh -c 'cp -p /etc/ufw/user.rules /etc/ufw/user.rules.signalbar && cp -p /etc/ufw/user6.rules /etc/ufw/user6.rules.signalbar && "
            + "{ systemctl stop \(unit).timer 2>/dev/null; systemd-run --quiet --collect --on-active=\(seconds) --timer-property=AccuracySec=1s "
            + "--unit=\(unit) /bin/sh -c \"\(restore(wasEnabled: wasEnabled))\"; }'"
    }

    /// Fails when the backups are gone, which means the timer already ran.
    static let disarm = "/bin/sh -c 'systemctl stop \(unit).timer 2>/dev/null; test -e /etc/ufw/user.rules.signalbar && rm -f \(backups)'"

    static func revertNow(wasEnabled: Bool) -> String {
        "/bin/sh -c 'systemctl stop \(unit).timer 2>/dev/null; \(restore(wasEnabled: wasEnabled))'"
    }
}
