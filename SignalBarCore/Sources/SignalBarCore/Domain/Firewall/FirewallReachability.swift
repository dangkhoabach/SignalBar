import Foundation

/// The SSH connection SignalBar itself is using, as the server sees it:
/// `$SSH_CONNECTION` (`client-ip client-port server-ip server-port`).
///
/// Taken from the server rather than from the app's settings because it is
/// what the firewall actually matches: through a VPN, NAT or a forwarded
/// port, the address and port the server sees differ from the ones this
/// Mac dialled.
public struct FirewallConnection: Codable, Equatable, Sendable {
    public var client: String
    public var server: String
    public var serverPort: Int

    public init(client: String, server: String, serverPort: Int) {
        self.client = client
        self.server = server
        self.serverPort = serverPort
    }

    public init?(sshConnection: String) {
        let fields = sshConnection.split(separator: " ").map(String.init)
        guard fields.count == 4, let port = Int(fields[3]),
              let client = Self.address(fields[0]), let server = Self.address(fields[2])
        else { return nil }
        self.init(client: client, server: server, serverPort: port)
    }

    /// An IPv4 client reaching a dual-stack socket can show up as
    /// `::ffff:a.b.c.d`; the firewall sees it as IPv4.
    private static func address(_ text: String) -> String? {
        let plain = text.hasPrefix("::ffff:") && text.contains(".") ? String(text.dropFirst(7)) : text
        return FirewallAddress(plain)?.canonical
    }

    var family: FirewallFamily? { FirewallAddress(client)?.family }
}

public enum FirewallVerdict: String, Codable, Sendable {
    case allowed, blocked, unknown
}

/// Whether a new SSH connection from this Mac would get through, worked out
/// from the rules alone.
///
/// Rules are taken in order and the first match decides, as in ufw; with
/// none matching, the default incoming policy does. Where a rule's match
/// depends on something not known here (the network interface, the
/// client's source port), an allow is assumed not to match and a deny is
/// assumed to, so a doubtful case reads as blocked rather than as safe.
///
/// Not modelled: `/etc/ufw/before.rules`, fail2ban, Docker's own chains and
/// any firewall in front of the server. Connections already open are never
/// cut by a rule change; only new ones are judged.
public enum FirewallReachability {
    public struct Result: Equatable, Sendable {
        public var verdict: FirewallVerdict
        /// The rule that decided, or `nil` when the default policy did.
        public var rule: FirewallRule?
    }

    public static func evaluate(
        rules: [FirewallRule], defaultIncoming: String, enabled: Bool, connection: FirewallConnection?
    ) -> Result {
        guard let connection, let family = connection.family else { return Result(verdict: .unknown, rule: nil) }
        guard enabled else { return Result(verdict: .allowed, rule: nil) }
        for rule in rules where rule.family == family && appliesToIncoming(rule) {
            guard covers(rule, connection) else { continue }
            let uncertain = rule.interfaceIn != nil || rule.sourcePort != "any" || rule.sourceApp != nil
            if rule.action.admits {
                if uncertain { continue }
                return Result(verdict: .allowed, rule: rule)
            }
            return Result(verdict: .blocked, rule: rule)
        }
        return Result(verdict: defaultIncoming == "ACCEPT" ? .allowed : .blocked, rule: nil)
    }

    /// Whether `rule` could decide the fate of `connection`, whatever its
    /// action: a change that adds, removes or alters such a rule is one to
    /// make with a way back.
    public static func isRelevant(_ rule: FirewallRule, to connection: FirewallConnection?) -> Bool {
        guard let connection, rule.family == connection.family else { return false }
        return appliesToIncoming(rule) && covers(rule, connection)
    }

    private static func appliesToIncoming(_ rule: FirewallRule) -> Bool {
        rule.direction == "in" && !rule.forward
    }

    private static func covers(_ rule: FirewallRule, _ connection: FirewallConnection) -> Bool {
        (rule.proto == "any" || rule.proto == "tcp")
            && portList(rule.destinationPort, contains: connection.serverPort)
            && address(rule.destination, contains: connection.server)
            && address(rule.source, contains: connection.client)
    }

    static func portList(_ list: String, contains port: Int) -> Bool {
        guard list != "any" else { return true }
        return list.split(separator: ",").contains { item in
            let bounds = item.split(separator: ":").compactMap { Int($0) }
            switch bounds.count {
            case 1: return bounds[0] == port
            case 2: return (bounds[0]...max(bounds[0], bounds[1])).contains(port)
            default: return false
            }
        }
    }

    private static func address(_ network: String, contains host: String) -> Bool {
        if FirewallAddress.isAny(network) { return true }
        guard let net = FirewallAddress(network), let address = FirewallAddress(host) else { return false }
        return net.contains(address)
    }
}

/// What a change would do to the rule list, worked out before running it so
/// the lockout check can refuse a change instead of undoing it.
///
/// Mirrors ufw 0.36: a rule that matches an existing one on everything but
/// the action and comment updates it where it is; an exact duplicate is
/// skipped; `insert n` places the IPv6 half before the IPv6 twin of rule
/// `n`, or at the end when it has none.
public enum FirewallSimulation {
    public static func apply(
        _ change: FirewallChange, to rules: [FirewallRule], ipv6Enabled: Bool,
        profiles: [String: FirewallAppProfile]
    ) -> [FirewallRule] {
        switch change {
        case .add(let spec, let position):
            return add(spec, at: position, to: rules, ipv6Enabled: ipv6Enabled, profiles: profiles)
        case .delete(let spec, _):
            return rules.filter { !(spec.matchesPosition(of: $0) && $0.action == spec.action) }
        case .replace(let old, let new, let number):
            if change.updatesInPlace {
                return add(new, at: .end, to: rules, ipv6Enabled: ipv6Enabled, profiles: profiles)
            }
            let added = add(new, at: .before(number), to: rules, ipv6Enabled: ipv6Enabled, profiles: profiles)
            return added.filter { !(old.matchesPosition(of: $0) && $0.action == old.action) }
        case .setEnabled, .unban:
            return rules
        }
    }

    private static func add(
        _ spec: FirewallRuleSpec, at position: FirewallPosition, to rules: [FirewallRule],
        ipv6Enabled: Bool, profiles: [String: FirewallAppProfile]
    ) -> [FirewallRule] {
        // Positions refer to the rules as they were before this add.
        let originalV4 = rules.filter { $0.family == .ipv4 }
        let originalV6 = rules.filter { $0.family == .ipv6 }
        var v4 = originalV4
        var v6 = originalV6
        for family in spec.families(ipv6Enabled: ipv6Enabled) {
            let at = index(for: position, family: family, v4: originalV4, v6: originalV6)
            for (offset, rule) in spec.rules(family: family, profiles: profiles).enumerated() {
                if family == .ipv4 {
                    insert(rule, into: &v4, at: at + offset)
                } else {
                    insert(rule, into: &v6, at: at + offset)
                }
            }
        }
        return v4 + v6
    }

    private static func insert(_ rule: FirewallRule, into list: inout [FirewallRule], at index: Int) {
        if let existing = list.firstIndex(where: { sameMatch($0, rule) }) {
            list[existing].action = rule.action
            list[existing].comment = rule.comment
        } else {
            list.insert(rule, at: min(index, list.count))
        }
    }

    private static func sameMatch(_ a: FirewallRule, _ b: FirewallRule) -> Bool {
        var a = a
        a.action = b.action
        a.comment = b.comment
        return a == b
    }

    private static func index(for position: FirewallPosition, family: FirewallFamily, v4: [FirewallRule], v6: [FirewallRule]) -> Int {
        let list = family == .ipv4 ? v4 : v6
        switch position {
        case .end:
            return list.count
        case .top:
            return 0
        case .before(let number):
            let inV4 = number <= v4.count
            let ownIndex = inV4 ? number - 1 : number - v4.count - 1
            if (family == .ipv4) == inV4 { return max(0, ownIndex) }
            let anchor = inV4 ? v4[safe: ownIndex] : v6[safe: ownIndex]
            guard let anchor, let twin = list.firstIndex(where: { $0.isTwin(of: anchor) }) else { return list.count }
            return twin
        }
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
