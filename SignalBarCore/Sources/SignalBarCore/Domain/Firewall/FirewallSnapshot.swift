import Foundation

/// What can be learned about a server's firewall without `sudo`: enough for
/// the status line, the lockout check's view of the connection, and for
/// watching the firewall in the background.
public struct FirewallProbe: Equatable, Sendable {
    public var connection: FirewallConnection?
    public var hasUFW = false
    public var hasFirewalld = false
    public var hasFail2ban = false
    public var hasSystemdRun = false
    public var hasDocker = false
    /// `ENABLED=` of `/etc/ufw/ufw.conf`: set by `ufw enable`, cleared by
    /// `ufw disable`.
    public var enabled = false
    public var ipv6 = true
    /// `ACCEPT`, `DROP` or `REJECT`, from `/etc/default/ufw`.
    public var defaultIncoming = "DROP"
    public var defaultOutgoing = "ACCEPT"
    public var defaultRouted = "DROP"
    /// Modification time and size of the two rule files: changes whenever
    /// a rule does, readable by any user.
    public var rulesStamp = ""
    public var profiles: [FirewallAppProfile] = []

    public init() {}

    /// A fixed script, run with `/bin/sh` whatever the login shell is, and
    /// with no single quote inside so it can sit in one. Every line prints
    /// `key=value`; the app profiles follow a marker line.
    public static let command = "/bin/sh -c '"
        + #"printf "ssh=%s\n" "$SSH_CONNECTION"; "#
        + #"for f in /usr/sbin/ufw /usr/bin/firewall-cmd /usr/bin/fail2ban-client /usr/bin/systemd-run; do [ -x "$f" ] && printf "has=%s\n" "${f##*/}"; done; "#
        + #"[ -S /var/run/docker.sock ] && echo has=docker; "#
        + #"grep -hE "^(ENABLED|IPV6|DEFAULT_INPUT_POLICY|DEFAULT_OUTPUT_POLICY|DEFAULT_FORWARD_POLICY)=" /etc/ufw/ufw.conf /etc/default/ufw 2>/dev/null; "#
        + #"stat -c "stamp=%Y %s" /etc/ufw/user.rules /etc/ufw/user6.rules 2>/dev/null; "#
        + #"echo --apps--; cat /etc/ufw/applications.d/* 2>/dev/null; true"#
        + "'"

    public static func parse(_ output: String) -> FirewallProbe {
        var probe = FirewallProbe()
        let sections = output.components(separatedBy: "--apps--\n")
        var stamps: [String] = []
        for line in sections[0].split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            switch pair[0] {
            case "ssh": probe.connection = FirewallConnection(sshConnection: value)
            case "has":
                switch value {
                case "ufw": probe.hasUFW = true
                case "firewall-cmd": probe.hasFirewalld = true
                case "fail2ban-client": probe.hasFail2ban = true
                case "systemd-run": probe.hasSystemdRun = true
                case "docker": probe.hasDocker = true
                default: break
                }
            case "ENABLED": probe.enabled = value == "yes"
            case "IPV6": probe.ipv6 = value == "yes"
            case "DEFAULT_INPUT_POLICY": probe.defaultIncoming = value
            case "DEFAULT_OUTPUT_POLICY": probe.defaultOutgoing = value
            case "DEFAULT_FORWARD_POLICY": probe.defaultRouted = value
            case "stamp": stamps.append(value)
            default: break
            }
        }
        probe.rulesStamp = stamps.joined(separator: " ")
        if sections.count > 1 {
            probe.profiles = FirewallAppProfile.parse(sections[1])
        }
        return probe
    }
}

/// The addresses fail2ban is banning in one jail.
public struct FirewallBan: Equatable, Sendable {
    public var jail: String
    public var addresses: [String]

    /// Reads `fail2ban-client banned`: `[{'sshd': ['203.0.113.5']}, {'nginx': []}]`.
    /// Only text that parses as an address is kept, since it may later be
    /// part of an `unban` command.
    public static func parse(_ output: String) -> [FirewallBan]? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
        guard let jailPattern = try? NSRegularExpression(pattern: #"'([^']+)':\s*\[([^\]]*)\]"#),
              let addressPattern = try? NSRegularExpression(pattern: #"'([^']+)'"#)
        else { return nil }
        let text = trimmed as NSString
        return jailPattern.matches(in: trimmed, range: NSRange(location: 0, length: text.length)).map { match in
            let list = text.substring(with: match.range(at: 2)) as NSString
            let addresses = addressPattern.matches(in: list as String, range: NSRange(location: 0, length: list.length))
                .map { list.substring(with: $0.range(at: 1)) }
                .filter { FirewallAddress($0) != nil }
            return FirewallBan(jail: text.substring(with: match.range(at: 1)), addresses: addresses)
        }
    }
}

/// Everything the Firewall tab shows, read over one SSH session.
public struct FirewallSnapshot: Equatable, Sendable {
    public var probe: FirewallProbe
    public var rules: [FirewallRule]
    public var skippedLines: Int
    /// `nil` when the server has no fail2ban.
    public var bans: [FirewallBan]?
    /// Why the bans couldn't be read, when fail2ban is installed but its
    /// service isn't answering.
    public var bansError: String?
    public var readAt: Date

    public var rows: [FirewallRuleRow] { UFWRulesParser.rows(for: rules) }

    public var profilesByName: [String: FirewallAppProfile] {
        Dictionary(probe.profiles.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Whether a new SSH connection from this Mac gets through the rules as
    /// they stand.
    public var reachability: FirewallReachability.Result {
        FirewallReachability.evaluate(
            rules: rules, defaultIncoming: probe.defaultIncoming, enabled: probe.enabled, connection: probe.connection
        )
    }

    /// The row whose rule lets this Mac's SSH connection in, for the
    /// "Your SSH" label. `rules` holds the IPv4 rules and then the IPv6
    /// ones, as ufw numbers them, so a rule's number is its index plus one.
    public var sshRowNumber: Int? {
        guard reachability.verdict == .allowed, let rule = reachability.rule,
              let index = rules.firstIndex(of: rule) else { return nil }
        return rows.first { $0.numbers.contains(index + 1) }?.number
    }
}
