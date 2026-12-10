import Foundation

public enum FirewallFamily: String, Codable, Sendable {
    case ipv4, ipv6
}

public enum FirewallRuleAction: String, Codable, Sendable, CaseIterable {
    case allow, deny, reject, limit

    /// `allow` and `limit` let a matching connection in; `limit` only
    /// refuses a source that opens six or more connections in 30 seconds.
    var admits: Bool { self == .allow || self == .limit }
}

/// One rule exactly as ufw stores it: a `### tuple ###` line of
/// `/etc/ufw/user.rules` (IPv4) or `/etc/ufw/user6.rules` (IPv6).
///
/// Read from those lines rather than from `ufw status`, whose columns are
/// fixed-width (long values run into the next column) and translated into
/// the server's language.
public struct FirewallRule: Codable, Equatable, Hashable, Sendable {
    public var action: FirewallRuleAction
    /// `""`, `"log"` or `"log-all"`.
    public var logType: String
    /// `any`, `tcp`, `udp`, or one of the rarer protocols ufw accepts.
    public var proto: String
    /// `any`, `22`, `80,443`, `65000:65008`, or a mix of those.
    public var destinationPort: String
    public var destination: String
    public var sourcePort: String
    public var source: String
    public var destinationApp: String?
    public var sourceApp: String?
    /// `in` or `out`.
    public var direction: String
    public var interfaceIn: String?
    public var interfaceOut: String?
    /// A `route` rule: traffic passing through the server, not to it.
    public var forward: Bool
    public var comment: String
    public var family: FirewallFamily

    public init(
        action: FirewallRuleAction, logType: String = "", proto: String = "any",
        destinationPort: String = "any", destination: String, sourcePort: String = "any",
        source: String, destinationApp: String? = nil, sourceApp: String? = nil,
        direction: String = "in", interfaceIn: String? = nil, interfaceOut: String? = nil,
        forward: Bool = false, comment: String = "", family: FirewallFamily
    ) {
        self.action = action
        self.logType = logType
        self.proto = proto
        self.destinationPort = destinationPort
        self.destination = destination
        self.sourcePort = sourcePort
        self.source = source
        self.destinationApp = destinationApp
        self.sourceApp = sourceApp
        self.direction = direction
        self.interfaceIn = interfaceIn
        self.interfaceOut = interfaceOut
        self.forward = forward
        self.comment = comment
        self.family = family
    }

    public var sourceIsAny: Bool { FirewallAddress.isAny(source) }
    public var destinationIsAny: Bool { FirewallAddress.isAny(destination) }

    /// Whether SignalBar's form can express this rule, and so edit or
    /// delete it: an incoming rule to this server, matched on protocol,
    /// destination port or app, and source. Everything else (routing,
    /// outgoing, per-interface, source ports, logging, other protocols) is
    /// shown but left to be changed on the server.
    public var isEditable: Bool {
        logType.isEmpty && !forward && direction == "in"
            && interfaceIn == nil && interfaceOut == nil
            && sourcePort == "any" && sourceApp == nil && destinationIsAny
            && (destinationApp != nil || ["any", "tcp", "udp"].contains(proto))
    }

    /// The same rule as ufw keeps it for the other address family, for
    /// rules that apply to every address.
    func isTwin(of other: FirewallRule) -> Bool {
        var mine = self
        var theirs = other
        guard sourceIsAny, destinationIsAny, other.sourceIsAny, other.destinationIsAny else { return false }
        mine.source = "any"; mine.destination = "any"; mine.family = .ipv4
        theirs.source = "any"; theirs.destination = "any"; theirs.family = .ipv4
        return mine == theirs
    }
}

/// A line of the rules table: one rule, or an IPv4 rule and its IPv6 twin
/// shown once, the way they were added.
public struct FirewallRuleRow: Identifiable, Equatable, Sendable {
    /// The IPv4 rule when there is one, otherwise the IPv6 rule.
    public let rule: FirewallRule
    public let families: [FirewallFamily]
    /// The numbers `ufw status numbered` shows for these rules: IPv4 rules
    /// first, then IPv6.
    public let numbers: [Int]

    public var id: Int { numbers[0] }
    public var number: Int { numbers[0] }
}

public enum UFWRulesParser {
    public struct Output: Equatable, Sendable {
        public var rules: [FirewallRule]
        /// Tuple lines that could not be read; shown as a count, never guessed at.
        public var skippedLines: Int
    }

    /// Reads `cat /etc/ufw/user.rules /etc/ufw/user6.rules`.
    ///
    /// The family comes from the chain the file declares (`:ufw-user-input`
    /// or `:ufw6-user-input`), so the result is right even when one of the
    /// two files is missing from the output.
    public static func parse(_ text: String) -> Output {
        var rules: [FirewallRule] = []
        var skipped = 0
        var family: FirewallFamily?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix(":ufw-user-input") {
                family = .ipv4
            } else if line.hasPrefix(":ufw6-user-input") {
                family = .ipv6
            } else if line.hasPrefix("### tuple ###") {
                if let family, let rule = parseTuple(String(line), family: family) {
                    rules.append(rule)
                } else {
                    skipped += 1
                }
            }
        }
        return Output(rules: rules, skippedLines: skipped)
    }

    /// One `### tuple ###` line, in the formats ufw 0.36 writes and reads
    /// (`backend_iptables.py`): 6 to 9 fields, then an optional hex comment.
    static func parseTuple(_ line: String, family: FirewallFamily) -> FirewallRule? {
        var body = String(line.dropFirst("### tuple ###".count))
        var comment = ""
        if let range = body.range(of: " comment=") {
            guard let decoded = decodeHex(String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)) else { return nil }
            comment = decoded
            body = String(body[..<range.lowerBound])
        }
        let fields = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard (6...9).contains(fields.count) else { return nil }

        var actionField = fields[0]
        var forward = false
        if actionField.hasPrefix("route:") {
            forward = true
            actionField.removeFirst("route:".count)
        }
        let actionParts = actionField.split(separator: "_", maxSplits: 1).map(String.init)
        guard let action = FirewallRuleAction(rawValue: actionParts[0]) else { return nil }
        let logType = actionParts.count > 1 ? actionParts[1] : ""
        guard ["", "log", "log-all"].contains(logType) else { return nil }

        var rule = FirewallRule(
            action: action, logType: logType, proto: fields[1], destinationPort: fields[2],
            destination: fields[3], sourcePort: fields[4], source: fields[5],
            forward: forward, comment: comment, family: family
        )
        if fields.count >= 8 {
            rule.destinationApp = appName(fields[6])
            rule.sourceApp = appName(fields[7])
        }
        if fields.count == 7 || fields.count == 9 {
            guard applyInterfaces(fields[fields.count - 1], to: &rule) else { return nil }
        }
        return rule
    }

    /// `in`, `out`, `in_eth0`, `out_eth0` or `in_eth0!out_eth1`.
    private static func applyInterfaces(_ field: String, to rule: inout FirewallRule) -> Bool {
        let parts = field.split(separator: "!").map(String.init)
        guard let first = parts.first else { return false }
        let direction = first.split(separator: "_", maxSplits: 1).map(String.init)
        guard direction[0] == "in" || direction[0] == "out" else { return false }
        rule.direction = direction[0]
        if parts.count == 2 {
            let out = parts[1].split(separator: "_", maxSplits: 1).map(String.init)
            guard direction[0] == "in", direction.count == 2, out.count == 2, out[0] == "out" else { return false }
            rule.interfaceIn = direction[1]
            rule.interfaceOut = out[1]
        } else if direction.count == 2 {
            if direction[0] == "in" { rule.interfaceIn = direction[1] } else { rule.interfaceOut = direction[1] }
        }
        return true
    }

    private static func appName(_ field: String) -> String? {
        field == "-" ? nil : field.replacingOccurrences(of: "%20", with: " ")
    }

    private static func decodeHex(_ hex: String) -> String? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Numbers the rules as `ufw status numbered` does (IPv4 first, then
    /// IPv6) and shows each IPv4 rule with its IPv6 twin as one row.
    public static func rows(for rules: [FirewallRule]) -> [FirewallRuleRow] {
        let v4 = rules.filter { $0.family == .ipv4 }
        let v6 = rules.filter { $0.family == .ipv6 }
        var twinUsed = Array(repeating: false, count: v6.count)
        var rows: [FirewallRuleRow] = []
        for (index, rule) in v4.enumerated() {
            if let twin = v6.indices.first(where: { !twinUsed[$0] && v6[$0].isTwin(of: rule) }) {
                twinUsed[twin] = true
                rows.append(FirewallRuleRow(rule: rule, families: [.ipv4, .ipv6], numbers: [index + 1, v4.count + twin + 1]))
            } else {
                rows.append(FirewallRuleRow(rule: rule, families: [.ipv4], numbers: [index + 1]))
            }
        }
        for (index, rule) in v6.enumerated() where !twinUsed[index] {
            rows.append(FirewallRuleRow(rule: rule, families: [.ipv6], numbers: [v4.count + index + 1]))
        }
        return rows.sorted { $0.number < $1.number }
    }
}
