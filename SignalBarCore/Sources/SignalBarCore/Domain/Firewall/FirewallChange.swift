import Foundation

public enum FirewallPosition: Codable, Equatable, Hashable, Sendable {
    /// After every rule: `ufw allow …`.
    case end
    /// Before every rule: `ufw prepend …`. A deny only works above the
    /// allow it carves an exception from, since the first match wins.
    case top
    /// Before the rule ufw numbers `n`: `ufw insert n …`.
    case before(Int)
}

/// One change SignalBar can make to a server's firewall. Every command it
/// sends is built from one of these, from values that went through
/// `FirewallRuleSpec.validated` or are fixed text.
public enum FirewallChange: Codable, Equatable, Hashable, Sendable {
    case add(FirewallRuleSpec, position: FirewallPosition)
    /// `number` is where the rule was, so an undo can put it back there.
    case delete(FirewallRuleSpec, number: Int?)
    /// Edit a rule. When only the action or comment change, ufw updates
    /// the rule where it is; otherwise the new rule is inserted at the old
    /// one's place first and the old one deleted after, so a failure in
    /// between leaves a rule too many rather than one missing.
    case replace(old: FirewallRuleSpec, new: FirewallRuleSpec, number: Int)
    case setEnabled(Bool)
    /// Lift a fail2ban ban on this address in every jail.
    case unban(String)

    /// The change that puts things back, for Undo. A lifted ban isn't
    /// re-imposed: SignalBar never bans by hand.
    public var inverse: FirewallChange? {
        switch self {
        case .add(let spec, _): .delete(spec, number: nil)
        case .delete(let spec, let number): .add(spec, position: number.map { .before($0) } ?? .end)
        case .replace(let old, let new, let number): .replace(old: new, new: old, number: number)
        case .setEnabled(let enabled): .setEnabled(!enabled)
        case .unban: nil
        }
    }

    public var updatesInPlace: Bool {
        guard case .replace(let old, let new, _) = self else { return false }
        return old.proto == new.proto && old.target == new.target && old.source == new.source
    }

    /// The commands, without `sudo`, in the order they run.
    public var commands: [String] {
        switch self {
        case .add(let spec, let position):
            [FirewallCommand.add(spec, position: position)]
        case .delete(let spec, _):
            [FirewallCommand.delete(spec)]
        case .replace(let old, let new, let number):
            updatesInPlace
                ? [FirewallCommand.add(new, position: .end)]
                : [FirewallCommand.add(new, position: .before(number)), FirewallCommand.delete(old)]
        case .setEnabled(let enabled):
            [enabled ? "/usr/sbin/ufw --force enable" : "/usr/sbin/ufw --force disable"]
        case .unban(let address):
            ["/usr/bin/fail2ban-client unban \(address)"]
        }
    }

    /// For the audit log: what happened, in terms a person reads.
    public var logName: String {
        switch self {
        case .add(let spec, _): "firewallAdd(\(spec.summary))"
        case .delete(let spec, _): "firewallDelete(\(spec.summary))"
        case .replace(let old, let new, _): "firewallEdit(\(old.summary) → \(new.summary))"
        case .setEnabled(let enabled): enabled ? "firewallEnable" : "firewallDisable"
        case .unban(let address): "firewallUnban(\(address))"
        }
    }
}

/// Builds ufw command lines. Only validated specs reach this point; the
/// two free-text values (app name and comment) go inside single quotes
/// and may not contain one.
public enum FirewallCommand {
    /// `cat` rather than `grep`: an exact command line a sudoers entry can
    /// name, with no pattern in it.
    public static let readRules = "/usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules"
    public static let readBans = "/usr/bin/fail2ban-client banned"

    /// A sudoers line that lets `user` read the rules and bans without a
    /// password, and nothing else: exact command lines, no wildcard.
    public static func sudoersReadLine(user: String) -> String {
        "\(user) ALL=(root) NOPASSWD: \(readRules), \(readBans)"
    }

    static func add(_ spec: FirewallRuleSpec, position: FirewallPosition) -> String {
        let prefix = switch position {
        case .end: ""
        case .top: "prepend "
        case .before(let number): "insert \(number) "
        }
        var command = "/usr/sbin/ufw \(prefix)\(spec.ufwArguments)"
        if !spec.comment.isEmpty {
            command += " comment '\(spec.comment)'"
        }
        return command
    }

    static func delete(_ spec: FirewallRuleSpec) -> String {
        "/usr/sbin/ufw delete \(spec.ufwArguments)"
    }
}

extension FirewallRuleSpec {
    /// Full ufw syntax: `allow proto tcp from any to any port 22`.
    var ufwArguments: String {
        var parts = [action.rawValue]
        if proto != .any { parts.append("proto \(proto.rawValue)") }
        parts.append("from \(source) to any")
        switch target {
        case .any: break
        case .ports(let ports): parts.append("port \(ports)")
        case .app(let name): parts.append("app '\(name)'")
        }
        return parts.joined(separator: " ")
    }

    /// `allow 22/tcp from any`, for logs and messages.
    public var summary: String {
        let to = switch target {
        case .any: "any"
        case .ports(let ports): proto == .any ? ports : "\(ports)/\(proto.rawValue)"
        case .app(let name): name
        }
        return "\(action.rawValue) \(to) from \(source)"
    }
}
