import Foundation
import Observation
import SignalBarCore

/// Drives the Firewall tab of `RemoteServerDetailView`: reads a server's ufw
/// rules and fail2ban bans through `FirewallManager`, and sends the changes
/// made in the tab. Every change goes through `FirewallManager.apply`, which
/// reads the rules again, refuses a change that would shut this Mac out, and
/// reads them once more afterwards.
@MainActor
@Observable
final class FirewallViewModel {
    enum Section: Hashable {
        case rules, banned
    }

    /// The message after a change, with the way back when there is one.
    struct Banner: Equatable {
        enum Style {
            case success, warning, failure
        }

        var style: Style
        var text: String
        var undo: FirewallChange?
    }

    enum Editor: Identifiable {
        case add
        case edit(FirewallRuleRow)

        var id: Int {
            switch self {
            case .add: 0
            case .edit(let row): row.number
            }
        }
    }

    /// A confirmation that needs the server's name typed, for the two
    /// changes that open or close the whole server at once.
    struct Toggle: Identifiable {
        var enable: Bool
        var id: Bool { enable }
    }

    private let repo: RemoteServerRepository?
    private let manager: FirewallManager?
    private let stateRepo: FirewallStateRepository?
    private let connectionRepo: ConnectionRepository?

    private(set) var server: RemoteServer?
    private(set) var snapshot: FirewallSnapshot?
    private(set) var isLoading = false
    /// What is being changed right now, for the progress line.
    private(set) var applying: String?
    private(set) var applyingWithSafetyNet = false
    /// Why the last read failed; shown in place of the rules.
    private(set) var loadError: String?
    var errorMessage: String?
    var banner: Banner?

    var section: Section = .rules
    var searchText = ""
    var selection: Set<Int> = []
    var editor: Editor?
    var pendingDelete: FirewallRuleRow?
    var pendingUnban: String?
    var pendingToggle: Toggle?

    /// Rules that appeared or went away since the tab last read them, when
    /// SignalBar didn't make that change.
    private(set) var addedOutside: [FirewallRule] = []
    private(set) var removedOutside: [FirewallRule] = []
    /// Public addresses this Mac had before, from the Connection tab.
    private(set) var previousAddresses: Set<String> = []
    /// This Mac's public addresses now, from the Connection tab.
    private(set) var currentPublicAddresses: [String] = []

    init(database: AppDatabase? = AppDatabase.shared, keychain: KeychainStoring = KeychainStore()) {
        let repo = database.map { RemoteServerRepository(dbQueue: $0.dbQueue, keychain: keychain) }
        self.repo = repo
        self.manager = repo.map { FirewallManager(repo: $0) }
        self.stateRepo = database.map { FirewallStateRepository(dbQueue: $0.dbQueue) }
        self.connectionRepo = database.map { ConnectionRepository(dbQueue: $0.dbQueue) }
    }

    // MARK: - Server

    /// Takes the server from the detail view. Another server, or the tab
    /// turned off, drops what was read.
    func show(_ server: RemoteServer) {
        let changed = self.server?.id != server.id || server.firewallAccess == .off
        self.server = server
        if changed {
            snapshot = nil
            loadError = nil
            banner = nil
            addedOutside = []
            removedOutside = []
        }
    }

    var canManage: Bool { server?.firewallAccess == .manage }

    /// Turns the tab on or off for this server, and the background watch.
    func setAccess(_ access: FirewallAccess, watch: Bool) {
        guard let repo, var server else { return }
        server.firewallAccess = access
        server.firewallWatch = access != .off && watch
        do {
            show(try repo.update(server))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Reading

    var isBusy: Bool { isLoading || applying != nil }

    func refresh() {
        guard let manager, let server, let serverId = server.id, !isBusy else { return }
        isLoading = true
        loadError = nil
        // What the tab saw last time, read before `snapshot(of:)` replaces it.
        let seenBefore = (try? stateRepo?.state(serverId: serverId))?.flatMap(\.rules)
        Task {
            defer {
                isLoading = false
                reloadServer(serverId)
            }
            do {
                let snapshot = try await manager.snapshot(of: server)
                guard self.server?.id == serverId else { return }
                self.snapshot = snapshot
                if let seenBefore, seenBefore != snapshot.rules {
                    addedOutside = snapshot.rules.filter { !seenBefore.contains($0) }
                    removedOutside = seenBefore.filter { !snapshot.rules.contains($0) }
                }
                loadAddressHistory()
                if snapshot.bans == nil { section = .rules }
            } catch {
                guard self.server?.id == serverId else { return }
                loadError = Self.message(for: error)
            }
        }
    }

    /// The row as saved now: the first read records the host key.
    private func reloadServer(_ serverId: Int64) {
        guard server?.id == serverId, let fresh = try? repo?.get(id: serverId) else { return }
        server = fresh
    }

    func dismissOutsideChanges() {
        addedOutside = []
        removedOutside = []
    }

    private func loadAddressHistory() {
        (currentPublicAddresses, previousAddresses) = Self.addresses(in: (try? connectionRepo?.history()) ?? [])
    }

    /// This Mac's public addresses now, and the ones it had before, from the
    /// Connection tab's history (newest first): the first record of each
    /// family is the address now.
    static func addresses(in history: [PublicIPRecord]) -> (current: [String], previous: Set<String>) {
        var current: [AddressFamily: String] = [:]
        var previous: Set<String> = []
        for record in history {
            if current[record.family] == nil {
                current[record.family] = record.ip
            } else {
                previous.insert(canonical(record.ip))
            }
        }
        let now = current.values.sorted()
        return (now, previous.subtracting(now.map(canonical)))
    }

    // MARK: - Rows

    var rows: [FirewallRuleRow] { snapshot?.rows ?? [] }

    var filteredRows: [FirewallRuleRow] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return rows }
        return rows.filter { row in
            let rule = row.rule
            let fields = [
                row.numbers.map(String.init).joined(separator: " "),
                FirewallLabels.destination(rule), FirewallLabels.source(rule),
                rule.action.rawValue, rule.comment,
            ]
            return fields.contains { $0.lowercased().contains(query) }
        }
    }

    var sshRowNumber: Int? { snapshot?.sshRowNumber }

    /// The address the server sees this Mac connect from.
    var myAddress: String? { snapshot?.probe.connection?.client }

    /// A rule whose source is an address this Mac used to have.
    func usesPreviousAddress(_ row: FirewallRuleRow) -> Bool {
        guard !row.rule.sourceIsAny else { return false }
        let source = Self.canonical(row.rule.source)
        return previousAddresses.contains(source) && source != myAddress.map(Self.canonical)
    }

    func row(number: Int) -> FirewallRuleRow? {
        rows.first { $0.number == number }
    }

    /// The ufw command that adds this rule, for "Copy ufw command".
    func ufwCommand(for row: FirewallRuleRow) -> String? {
        guard let spec = FirewallRuleSpec(row.rule) else { return nil }
        return FirewallChange.add(spec, position: .end).commands.first.map { "sudo " + Self.shortUFW($0) }
    }

    // MARK: - Changes

    func delete(_ row: FirewallRuleRow) {
        guard let spec = FirewallRuleSpec(row.rule) else { return }
        apply(.delete(spec, number: row.number))
    }

    func unban(_ address: String) {
        apply(.unban(address))
    }

    /// Lets this Mac's current address in where the rule let in an old one:
    /// the new rule goes in at the same place before the old one is removed.
    func replacePreviousAddress(in row: FirewallRuleRow) {
        guard let old = FirewallRuleSpec(row.rule), let myAddress else { return }
        var new = old
        new.source = myAddress
        apply(.replace(old: old, new: new, number: row.number))
    }

    func undo(_ change: FirewallChange) {
        banner = nil
        // Turning UFW on or off still asks for the server's name.
        if case .setEnabled(let enable) = change {
            pendingToggle = Toggle(enable: enable)
        } else {
            apply(change)
        }
    }

    /// What `change` does, judged against the rules on screen; the form and
    /// the confirmations use it before anything is sent.
    func preview(_ change: FirewallChange) -> Result<FirewallChangePreview, FirewallError>? {
        guard let snapshot else { return nil }
        return Result { () throws(FirewallError) in try FirewallManager.preview(change, on: snapshot) }
    }

    func apply(_ change: FirewallChange) {
        guard let manager, let server, let serverId = server.id, let seen = snapshot, !isBusy else { return }
        let safetyNet = (try? preview(change)?.get())?.needsSafetyNet == true && seen.probe.hasSystemdRun
        applying = change.logName
        applyingWithSafetyNet = safetyNet
        banner = nil
        Task {
            defer {
                applying = nil
                applyingWithSafetyNet = false
                reloadServer(serverId)
            }
            do {
                let outcome = try await manager.apply(change, on: server, seen: seen)
                guard self.server?.id == serverId else { return }
                snapshot = outcome.snapshot
                selection = []
                dismissOutsideChanges()
                banner = Self.banner(for: outcome)
            } catch {
                guard self.server?.id == serverId else { return }
                if case FirewallError.changedOnServer = error {
                    // Show what is there now, so the user can decide again.
                    // The new task runs once this one has cleared `applying`.
                    Task { refresh() }
                }
                banner = Banner(style: .failure, text: Self.message(for: error))
            }
        }
    }

    private static func banner(for outcome: FirewallApplyOutcome) -> Banner {
        let output = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
        switch outcome.kind {
        case .applied:
            return Banner(style: .success, text: doneText(for: outcome.change), undo: outcome.change.inverse)
        case .notAsExpected:
            return Banner(style: .warning, text: AppLocale.string("The commands ran, but the rules read back don't show the change. The list shows what the server has now."))
        case .commandFailed:
            let text = AppLocale.string("ufw reported an error, so the change stopped.")
            return Banner(style: .failure, text: output.isEmpty ? text : text + "\n" + output)
        case .undoneLockout:
            return Banner(style: .warning, text: AppLocale.string("Undone: the rules on the server blocked new SSH connections from this Mac."))
        case .revertedNoReconnect:
            return Banner(style: .warning, text: AppLocale.string("The previous rules are back: SignalBar couldn't open a new SSH connection after the change."))
        case .revertedByTimer:
            return Banner(style: .warning, text: AppLocale.string("The server put the previous rules back before SignalBar could confirm the change."))
        }
    }

    private static func doneText(for change: FirewallChange) -> String {
        switch change {
        case .add: AppLocale.string("Rule added.")
        case .delete: AppLocale.string("Rule deleted.")
        case .replace: AppLocale.string("Rule saved.")
        case .setEnabled(true): AppLocale.string("The firewall is on.")
        case .setEnabled(false): AppLocale.string("The firewall is off.")
        case .unban(let address): AppLocale.string("\(address) is no longer banned.")
        }
    }

    // MARK: - Text

    /// `/usr/sbin/ufw allow …` as people type it: `ufw allow …`.
    static func shortUFW(_ command: String) -> String {
        command.replacingOccurrences(of: "/usr/sbin/ufw ", with: "ufw ")
            .replacingOccurrences(of: "/usr/bin/fail2ban-client ", with: "fail2ban-client ")
    }

    static func canonical(_ address: String) -> String {
        FirewallAddress(address)?.canonical ?? address
    }

    /// Core's errors are in English; these are the ones the tab shows often
    /// enough to be worth the user's language.
    static func message(for error: any Error) -> String {
        switch error {
        case let error as FirewallError:
            switch error {
            case .accessOff: return AppLocale.string("The Firewall tab is off for this server.")
            case .readOnly: return AppLocale.string("This server's firewall is set to read-only in SignalBar.")
            case .readFailed(let detail): return AppLocale.string("Couldn't read the firewall rules: \(detail)")
            case .changedOnServer: return AppLocale.string("The rules on the server changed since they were shown. Look at them again before changing anything.")
            case .wouldLockOut: return AppLocale.string("This would block new SSH connections from this Mac, so it wasn't done.")
            case .invalid(let problem): return message(for: problem)
            case .invalidPosition: return AppLocale.string("That position isn't in the rule list any more.")
            case .unknownBan: return AppLocale.string("That address isn't banned any more.")
            case .safetyNetFailed(let detail): return AppLocale.string("Couldn't set up the automatic restore, so nothing was changed: \(detail)")
            }
        case let problem as FirewallSpecProblem:
            return message(for: problem)
        case let error as SudoError:
            switch error {
            case .passwordMissing: return AppLocale.string("No sudo password is stored for this server. Enter it in the server's settings.")
            case .passwordRejected: return AppLocale.string("The server rejected the sudo password. It has been removed: enter it again in the server's settings.")
            case .needsNewerMacOS: return AppLocale.string("Sending a sudo password needs macOS 15 or later. Allow the commands without a password in sudoers instead.")
            }
        default:
            return ServerErrorText.message(for: error)
        }
    }

    static func message(for problem: FirewallSpecProblem) -> String {
        switch problem {
        case .emptyPorts: AppLocale.string("Enter a port.")
        case .invalidPort(let value): AppLocale.string("\"\(value)\" isn't a port from 1 to 65535 or a range like 8000:8100.")
        case .tooManyPorts: AppLocale.string("A rule takes at most 15 ports, a range counting as two.")
        case .protocolRequired: AppLocale.string("Choose TCP or UDP for a list or a range of ports.")
        case .appWithProtocol: AppLocale.string("An app profile already sets its protocol.")
        case .invalidAppName: AppLocale.string("That app profile name can't be used.")
        case .unknownApp(let name): AppLocale.string("The server has no app profile named \"\(name)\".")
        case .invalidSource: AppLocale.string("Enter an IPv4 or IPv6 address, or a network such as 203.0.113.0/24.")
        case .invalidComment: AppLocale.string("A comment can't contain an apostrophe or a line break.")
        case .commentTooLong: AppLocale.string("Keep the comment under 100 characters.")
        }
    }
}
