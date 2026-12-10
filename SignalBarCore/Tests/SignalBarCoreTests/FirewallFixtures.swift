import Foundation
@testable import SignalBarCore

/// Output captured from ufw 0.36.2 on Ubuntu 24.04 (the lab container),
/// with documentation addresses only.
enum FirewallFixtures {
    static let rulesFiles = """
        *filter
        :ufw-user-input - [0:0]
        :ufw-user-output - [0:0]
        :ufw-user-forward - [0:0]
        ### RULES ###

        ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in
        -A ufw-user-input -p tcp --dport 22 -j ACCEPT

        ### tuple ### allow tcp 65000:65008 0.0.0.0/0 any 203.0.113.7 in comment=56c4836e207068c3b26e67
        -A ufw-user-input -p tcp -m multiport --dports 65000:65008 -s 203.0.113.7 -j ACCEPT

        ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 OpenSSH - in
        -A ufw-user-input -p tcp --dport 22 -j ACCEPT -m comment --comment 'dapp_OpenSSH'

        ### tuple ### allow tcp 9340 0.0.0.0/0 any 0.0.0.0/0 in comment=506f72742063686f20746869657420626920415443
        -A ufw-user-input -p tcp --dport 9340 -j ACCEPT

        ### tuple ### allow tcp 5432,6379 0.0.0.0/0 any 198.51.100.4 in
        -A ufw-user-input -p tcp -m multiport --dports 5432,6379 -s 198.51.100.4 -j ACCEPT

        ### tuple ### deny any any 0.0.0.0/0 any 192.0.2.0/24 in
        -A ufw-user-input -s 192.0.2.0/24 -j DROP

        ### tuple ### limit tcp 2200 0.0.0.0/0 any 0.0.0.0/0 in

        ### tuple ### allow any 8080 0.0.0.0/0 any 0.0.0.0/0 in_eth0

        ### tuple ### route:allow tcp 80 0.0.0.0/0 any 0.0.0.0/0 in

        ### tuple ### allow udp 53 0.0.0.0/0 any 0.0.0.0/0 out

        ### tuple ### allow_log tcp 25 0.0.0.0/0 any 0.0.0.0/0 in

        ### END RULES ###
        COMMIT
        *filter
        :ufw6-user-input - [0:0]
        :ufw6-user-output - [0:0]
        ### RULES ###

        ### tuple ### allow tcp 22 ::/0 any ::/0 in

        ### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in

        ### tuple ### allow tcp 9340 ::/0 any ::/0 in comment=506f72742063686f20746869657420626920415443

        ### tuple ### limit tcp 2200 ::/0 any ::/0 in

        ### tuple ### allow any 8080 ::/0 any ::/0 in_eth0

        ### tuple ### route:allow tcp 80 ::/0 any ::/0 in

        ### tuple ### allow udp 53 ::/0 any ::/0 out

        ### tuple ### allow_log tcp 25 ::/0 any ::/0 in

        ### END RULES ###
        COMMIT

        """

    /// A small rule set: SSH open to everyone, and one web port.
    static let simpleRules = """
        *filter
        :ufw-user-input - [0:0]
        ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in
        ### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in
        COMMIT
        *filter
        :ufw6-user-input - [0:0]
        ### tuple ### allow tcp 22 ::/0 any ::/0 in
        ### tuple ### allow tcp 443 ::/0 any ::/0 in
        COMMIT

        """

    static func probe(enabled: Bool = true, client: String = "198.51.100.20", systemdRun: Bool = true) -> String {
        """
        ssh=\(client) 51000 192.0.2.10 22
        has=ufw
        has=fail2ban-client
        \(systemdRun ? "has=systemd-run" : "")
        ENABLED=\(enabled ? "yes" : "no")
        LOGLEVEL=low
        IPV6=yes
        DEFAULT_INPUT_POLICY="DROP"
        DEFAULT_OUTPUT_POLICY="ACCEPT"
        DEFAULT_FORWARD_POLICY="DROP"
        stamp=1796913113 3477
        stamp=1796913113 2762
        --apps--
        [OpenSSH]
        title=Secure shell server, an rshd replacement
        description=OpenSSH is a free implementation of the Secure Shell protocol.
        ports=22/tcp

        """
    }

    static let bans = "[{'sshd': ['203.0.113.50', '198.51.100.9']}, {'nginx-http-auth': []}]\n"

    static func ok(_ stdout: String = "", stderr: String = "") -> Result<SSHCommandResult, any Error> {
        .success(SSHCommandResult(exitCode: 0, stdout: stdout, stderr: stderr))
    }

    static func failed(_ stderr: String, exitCode: Int = 1) -> Result<SSHCommandResult, any Error> {
        .success(SSHCommandResult(exitCode: exitCode, stdout: "", stderr: stderr))
    }

    /// The three answers of one full read: probe, rules, bans.
    static func read(rules: String = simpleRules, enabled: Bool = true, systemdRun: Bool = true) -> [Result<SSHCommandResult, any Error>] {
        [ok(probe(enabled: enabled, systemdRun: systemdRun)), ok(rules), ok(bans)]
    }

    static func snapshot(rules: String = simpleRules, enabled: Bool = true, client: String = "198.51.100.20") -> FirewallSnapshot {
        let parsed = UFWRulesParser.parse(rules)
        return FirewallSnapshot(
            probe: FirewallProbe.parse(probe(enabled: enabled, client: client)), rules: parsed.rules,
            skippedLines: parsed.skippedLines, bans: FirewallBan.parse(bans), bansError: nil, readAt: Date()
        )
    }
}
