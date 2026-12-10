import Foundation

public enum FirewallProtocol: String, Codable, Sendable, CaseIterable {
    case any, tcp, udp
}

/// What the rule form can express, and so everything SignalBar can ever
/// ask ufw to add or delete: an incoming rule matched on protocol, one
/// destination (a port list, an app profile or every port) and a source.
public struct FirewallRuleSpec: Codable, Equatable, Hashable, Sendable {
    public enum Target: Codable, Equatable, Hashable, Sendable {
        /// Every port: `ufw deny from 192.0.2.0/24`.
        case any
        /// `22`, `80,443`, `65000:65008`, or a mix.
        case ports(String)
        /// An application profile from `/etc/ufw/applications.d`.
        case app(String)
    }

    public var action: FirewallRuleAction
    public var proto: FirewallProtocol
    public var target: Target
    /// `any`, or an address or network in canonical form.
    public var source: String
    public var comment: String

    public init(action: FirewallRuleAction, proto: FirewallProtocol = .any, target: Target, source: String = "any", comment: String = "") {
        self.action = action
        self.proto = proto
        self.target = target
        self.source = source
        self.comment = comment
    }

    /// The form's view of a rule read from the server; `nil` for a rule the
    /// form can't express (`FirewallRule.isEditable`).
    public init?(_ rule: FirewallRule) {
        guard rule.isEditable else { return nil }
        action = rule.action
        if let app = rule.destinationApp {
            // ufw stores an app rule with the protocol and ports of its
            // profile, but takes it back only as `app <name>` on its own.
            target = .app(app)
            proto = .any
        } else {
            guard let parsed = FirewallProtocol(rawValue: rule.proto) else { return nil }
            proto = parsed
            target = rule.destinationPort == "any" ? .any : .ports(rule.destinationPort)
        }
        source = rule.sourceIsAny ? "any" : rule.source
        comment = rule.comment
    }

    /// Whether `rule` is one of the rules ufw creates for this spec. The
    /// comment and action are left out, as ufw leaves them out when it
    /// decides that an added rule updates an existing one.
    public func matchesPosition(of rule: FirewallRule) -> Bool {
        guard let other = FirewallRuleSpec(rule) else { return false }
        return other.proto == proto && other.target == target && other.source == source
    }

    public func matches(_ rule: FirewallRule) -> Bool {
        matchesPosition(of: rule) && rule.action == action && rule.comment == comment
    }

    /// The families ufw adds this rule to.
    func families(ipv6Enabled: Bool) -> [FirewallFamily] {
        guard source == "any" else {
            return [FirewallAddress(source)?.family ?? .ipv4]
        }
        return ipv6Enabled ? [.ipv4, .ipv6] : [.ipv4]
    }

    /// The rules ufw would store for one family, for the lockout check: one,
    /// or one per protocol of an app profile.
    func rules(family: FirewallFamily, profiles: [String: FirewallAppProfile]) -> [FirewallRule] {
        let anyAddress = family == .ipv4 ? "0.0.0.0/0" : "::/0"
        let base = FirewallRule(
            action: action, proto: proto.rawValue, destination: anyAddress,
            source: source == "any" ? anyAddress : source, comment: comment, family: family
        )
        switch target {
        case .any:
            return [base]
        case .ports(let ports):
            var rule = base
            rule.destinationPort = ports
            return [rule]
        case .app(let name):
            let entries = profiles[name]?.entries ?? []
            return entries.map { entry in
                var rule = base
                rule.destinationApp = name
                rule.destinationPort = entry.ports
                rule.proto = entry.proto
                return rule
            }
        }
    }
}

/// An app profile from `/etc/ufw/applications.d`: its name and the ports
/// its `ports=` line opens, one entry per protocol.
public struct FirewallAppProfile: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var ports: String
        public var proto: String
    }

    public var name: String
    public var entries: [Entry]

    /// Reads the profile files, as `cat /etc/ufw/applications.d/*` prints
    /// them. A section without a `ports=` line still names a profile.
    public static func parse(_ text: String) -> [FirewallAppProfile] {
        var profiles: [FirewallAppProfile] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 {
                profiles.append(FirewallAppProfile(name: String(trimmed.dropFirst().dropLast()), entries: []))
            } else if trimmed.hasPrefix("ports="), !profiles.isEmpty {
                let value = trimmed.dropFirst("ports=".count)
                for part in value.split(separator: "|") {
                    let pieces = part.split(separator: "/", maxSplits: 1).map(String.init)
                    let ports = pieces[0].trimmingCharacters(in: .whitespaces)
                    let proto = pieces.count == 2 ? pieces[1].trimmingCharacters(in: .whitespaces) : "any"
                    profiles[profiles.count - 1].entries.append(Entry(ports: ports, proto: proto))
                }
            }
        }
        return profiles
    }
}

public enum FirewallSpecProblem: Error, Equatable, Sendable {
    case emptyPorts
    case invalidPort(String)
    case tooManyPorts
    case protocolRequired
    case appWithProtocol
    case invalidAppName
    case unknownApp(String)
    case invalidSource
    case invalidComment
    case commentTooLong
}

extension FirewallSpecProblem: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .emptyPorts: "Enter a port."
        case .invalidPort(let value): "\"\(value)\" isn't a port from 1 to 65535 or a range like 8000:8100."
        case .tooManyPorts: "A rule takes at most 15 ports, a range counting as two."
        case .protocolRequired: "Choose TCP or UDP for a list or a range of ports."
        case .appWithProtocol: "An app profile already sets its protocol."
        case .invalidAppName: "That app profile name can't be used."
        case .unknownApp(let name): "The server has no app profile named \"\(name)\"."
        case .invalidSource: "Enter an IPv4 or IPv6 address, or a network such as 203.0.113.0/24."
        case .invalidComment: "A comment can't contain an apostrophe or a line break."
        case .commentTooLong: "Keep the comment under 100 characters."
        }
    }
}

extension FirewallRuleSpec {
    public static let maxCommentLength = 100
    /// iptables' `multiport` match takes 15 ports, a range counting as two.
    static let maxPortSlots = 15

    /// The spec in the exact form sent to ufw, or the first thing wrong
    /// with it. Runs in the form and again before any command is built.
    public func validated(appProfiles: [String]? = nil) throws(FirewallSpecProblem) -> FirewallRuleSpec {
        var result = self

        switch target {
        case .any:
            break
        case .ports(let text):
            let items = text.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard !(items.count == 1 && items[0].isEmpty) else { throw .emptyPorts }
            var slots = 0
            for item in items {
                let bounds = item.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard (1...2).contains(bounds.count), bounds.allSatisfy(Self.isPort) else { throw .invalidPort(item) }
                if bounds.count == 2 {
                    guard Int(bounds[0])! < Int(bounds[1])! else { throw .invalidPort(item) }
                    slots += 2
                } else {
                    slots += 1
                }
            }
            guard slots <= Self.maxPortSlots else { throw .tooManyPorts }
            let joined = items.joined(separator: ",")
            if (items.count > 1 || joined.contains(":")) && proto == .any { throw .protocolRequired }
            result.target = .ports(joined)
        case .app(let name):
            guard proto == .any else { throw .appWithProtocol }
            guard Self.isValidAppName(name) else { throw .invalidAppName }
            if let appProfiles, !appProfiles.contains(name) { throw .unknownApp(name) }
        }

        let source = source.trimmingCharacters(in: .whitespaces)
        if source.isEmpty || source.lowercased() == "any" {
            result.source = "any"
        } else {
            guard let address = FirewallAddress(source) else { throw .invalidSource }
            result.source = address.canonical
        }

        let comment = comment.trimmingCharacters(in: .whitespaces)
        // ufw rejects an apostrophe in a comment, and the comment is passed
        // inside single quotes; nothing else in it reaches the shell.
        guard !comment.contains("'"), comment.rangeOfCharacter(from: .controlCharacters) == nil else { throw .invalidComment }
        guard comment.count <= Self.maxCommentLength else { throw .commentTooLong }
        result.comment = comment
        return result
    }

    private static func isPort(_ text: String) -> Bool {
        guard !text.isEmpty, text.allSatisfy(\.isASCIIDigit), let value = Int(text) else { return false }
        return String(value) == text && (1...65535).contains(value)
    }

    /// The characters ufw's own profile names use. The name is passed
    /// inside single quotes.
    public static func isValidAppName(_ name: String) -> Bool {
        name.count <= 64
            && name.range(of: #"^[A-Za-z0-9][A-Za-z0-9 ._+-]*$"#, options: .regularExpression) != nil
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
