import Foundation
import Testing
@testable import SignalBarCore

@Suite struct UFWRulesParserTests {
    @Test func readsEveryTupleWithItsFamily() {
        let output = UFWRulesParser.parse(FirewallFixtures.rulesFiles)
        #expect(output.skippedLines == 0)
        #expect(output.rules.filter { $0.family == .ipv4 }.count == 11)
        #expect(output.rules.filter { $0.family == .ipv6 }.count == 8)

        let office = output.rules[1]
        #expect(office.destinationPort == "65000:65008")
        #expect(office.source == "203.0.113.7")
        #expect(office.comment == "Văn phòng")
        #expect(office.isEditable)

        let app = output.rules[2]
        #expect(app.destinationApp == "OpenSSH")
        #expect(app.destinationPort == "22")
        #expect(app.isEditable)

        let deny = output.rules[5]
        #expect(deny.action == .deny && deny.proto == "any" && deny.destinationPort == "any" && deny.source == "192.0.2.0/24")
    }

    @Test func marksWhatTheFormCannotExpressAsLocked() {
        let rules = UFWRulesParser.parse(FirewallFixtures.rulesFiles).rules
        let iface = rules[7], route = rules[8], out = rules[9], logged = rules[10]
        #expect(iface.interfaceIn == "eth0" && !iface.isEditable)
        #expect(route.forward && !route.isEditable)
        #expect(out.direction == "out" && !out.isEditable)
        #expect(logged.logType == "log" && logged.action == .allow && !logged.isEditable)
        #expect(rules[6].action == .limit && rules[6].isEditable)
    }

    @Test func readsBothInterfacesAndLogAll() {
        let rule = UFWRulesParser.parseTuple("### tuple ### deny_log-all tcp 22 0.0.0.0/0 any 0.0.0.0/0 in_eth0!out_eth1", family: .ipv4)
        #expect(rule?.logType == "log-all")
        #expect(rule?.interfaceIn == "eth0" && rule?.interfaceOut == "eth1")
    }

    @Test func readsTheOldSixFieldFormatAsIncoming() {
        let rule = UFWRulesParser.parseTuple("### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0", family: .ipv4)
        #expect(rule?.direction == "in")
        #expect(rule?.isEditable == true)
    }

    @Test func appNamesWithSpaces() {
        let rule = UFWRulesParser.parseTuple("### tuple ### allow tcp 80,443 0.0.0.0/0 any 0.0.0.0/0 Nginx%20Full - in", family: .ipv4)
        #expect(rule?.destinationApp == "Nginx Full")
        #expect(FirewallRuleSpec(rule!)?.target == .app("Nginx Full"))
    }

    @Test func countsLinesItCannotRead() {
        let text = """
            :ufw-user-input - [0:0]
            ### tuple ### allow tcp
            ### tuple ### explode tcp 22 0.0.0.0/0 any 0.0.0.0/0 in
            ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in comment=zz
            ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in
            """
        let output = UFWRulesParser.parse(text)
        #expect(output.rules.count == 1)
        #expect(output.skippedLines == 3)
    }

    @Test func tuplesBeforeAnyChainAreNotGuessedAt() {
        #expect(UFWRulesParser.parse("### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in").skippedLines == 1)
    }

    @Test func rowsPairTwinsAndKeepUfwNumbers() {
        let rows = UFWRulesParser.rows(for: UFWRulesParser.parse(FirewallFixtures.rulesFiles).rules)
        #expect(rows.count == 11)
        #expect(rows[0].families == [.ipv4, .ipv6] && rows[0].numbers == [1, 12])
        #expect(rows[1].families == [.ipv4] && rows[1].numbers == [2])
        #expect(rows[2].numbers == [3, 13])
        #expect(rows[3].numbers == [4, 14] && rows[3].rule.comment == "Port cho thiet bi ATC")
        #expect(rows.map(\.number) == Array(1...11))
    }

    @Test func anIPv6OnlyRuleGetsItsOwnRowAfterTheIPv4Ones() {
        let text = """
            :ufw-user-input - [0:0]
            ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in
            :ufw6-user-input - [0:0]
            ### tuple ### allow tcp 443 ::/0 any 2001:db8::/32 in
            ### tuple ### allow tcp 22 ::/0 any ::/0 in
            """
        let rows = UFWRulesParser.rows(for: UFWRulesParser.parse(text).rules)
        #expect(rows.map(\.numbers) == [[1, 3], [2]])
        #expect(rows[1].families == [.ipv6])
    }
}

@Suite struct FirewallAddressTests {
    @Test func canonicalFormMatchesWhatUfwStores() {
        #expect(FirewallAddress("203.0.113.5")?.canonical == "203.0.113.5")
        #expect(FirewallAddress("203.0.113.5/24")?.canonical == "203.0.113.0/24")
        #expect(FirewallAddress("203.0.113.5/32")?.canonical == "203.0.113.5")
        #expect(FirewallAddress("2001:DB8:0:0::1")?.canonical == "2001:db8::1")
        #expect(FirewallAddress("2001:db8::1/32")?.canonical == "2001:db8::/32")
        #expect(FirewallAddress("0.0.0.0/0")?.canonical == "0.0.0.0/0")
    }

    @Test func rejectsAnythingElse() {
        for text in ["", "any", "203.0.113", "203.0.113.5/33", "203.0.113.5/", "203.0.113.5/24/1", "203.0.113.5/ 24",
                     "example.com", "203.0.113.5;id", "203.0.113.5\n", "2001:db8::1/129", "1.2.3.4/024"] {
            #expect(FirewallAddress(text) == nil, "\(text)")
        }
    }

    @Test func containment() {
        let net = FirewallAddress("203.0.113.0/24")!
        #expect(net.contains(FirewallAddress("203.0.113.200")!))
        #expect(!net.contains(FirewallAddress("203.0.114.1")!))
        #expect(!net.contains(FirewallAddress("2001:db8::1")!))
        #expect(FirewallAddress("2001:db8::/32")!.contains(FirewallAddress("2001:db8:ffff::1")!))
        #expect(FirewallAddress("203.0.113.0/25")!.contains(FirewallAddress("203.0.113.127")!))
        #expect(!FirewallAddress("203.0.113.0/25")!.contains(FirewallAddress("203.0.113.128")!))
    }
}

@Suite struct FirewallRuleSpecTests {
    private func problem(_ spec: FirewallRuleSpec, profiles: [String]? = nil) -> FirewallSpecProblem? {
        do {
            _ = try spec.validated(appProfiles: profiles)
            return nil
        } catch {
            return error
        }
    }

    @Test func normalizesWhatItAccepts() throws {
        let spec = try FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports(" 80, 443 ,8000:8100"), source: " 203.0.113.9/24 ", comment: " Web ").validated()
        #expect(spec.target == .ports("80,443,8000:8100"))
        #expect(spec.source == "203.0.113.0/24")
        #expect(spec.comment == "Web")
        #expect(try FirewallRuleSpec(action: .deny, target: .any, source: "ANY").validated().source == "any")
        #expect(try FirewallRuleSpec(action: .allow, target: .ports("22"), comment: "Văn phòng – chi nhánh 2").validated().comment == "Văn phòng – chi nhánh 2")
    }

    @Test func rejectsBadPorts() {
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports(""))) == .emptyPorts)
        for bad in ["0", "65536", "22;id", "22 23", "8100:8000", "8000:8000", "80,,443", "abc", "022", "-1", "80:90:100", "２２"] {
            #expect(problem(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports(bad))) != nil, "\(bad)")
        }
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports("80,443"))) == .protocolRequired)
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports("8000:8100"))) == .protocolRequired)
        let sixteen = (1...16).map(String.init).joined(separator: ",")
        #expect(problem(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports(sixteen))) == .tooManyPorts)
        let eightRanges = (1...8).map { "\($0 * 10):\($0 * 10 + 1)" }.joined(separator: ",")
        #expect(problem(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports(eightRanges))) == .tooManyPorts)
    }

    @Test func rejectsBadSourcesCommentsAndApps() {
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports("22"), source: "203.0.113.5; reboot")) == .invalidSource)
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports("22"), comment: "it's")) == .invalidComment)
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports("22"), comment: "a\nb")) == .invalidComment)
        #expect(problem(FirewallRuleSpec(action: .allow, target: .ports("22"), comment: String(repeating: "x", count: 101))) == .commentTooLong)
        #expect(problem(FirewallRuleSpec(action: .allow, proto: .tcp, target: .app("OpenSSH"))) == .appWithProtocol)
        #expect(problem(FirewallRuleSpec(action: .allow, target: .app("Open'SSH"))) == .invalidAppName)
        #expect(problem(FirewallRuleSpec(action: .allow, target: .app("Nginx Full")), profiles: ["OpenSSH"]) == .unknownApp("Nginx Full"))
        #expect(problem(FirewallRuleSpec(action: .allow, target: .app("Nginx Full")), profiles: ["Nginx Full"]) == nil)
    }

    @Test func buildsUfwCommandsInFullSyntax() throws {
        let port = try FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("9340"), comment: "Thiết bị").validated()
        #expect(FirewallChange.add(port, position: .end).commands == ["/usr/sbin/ufw allow proto tcp from any to any port 9340 comment 'Thiết bị'"])
        #expect(FirewallChange.add(port, position: .top).commands == ["/usr/sbin/ufw prepend allow proto tcp from any to any port 9340 comment 'Thiết bị'"])
        #expect(FirewallChange.delete(port, number: 4).commands == ["/usr/sbin/ufw delete allow proto tcp from any to any port 9340"])

        let app = try FirewallRuleSpec(action: .limit, target: .app("Nginx Full"), source: "2001:db8::/32").validated()
        #expect(FirewallChange.add(app, position: .before(3)).commands == ["/usr/sbin/ufw insert 3 limit from 2001:db8::/32 to any app 'Nginx Full'"])

        let block = try FirewallRuleSpec(action: .deny, target: .any, source: "192.0.2.0/24").validated()
        #expect(FirewallChange.add(block, position: .top).commands == ["/usr/sbin/ufw prepend deny from 192.0.2.0/24 to any"])
    }

    @Test func editsInPlaceOnlyWhenTheMatchIsUnchanged() throws {
        let old = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("9340"))
        var newAction = old
        newAction.action = .deny
        newAction.comment = "tắt"
        #expect(FirewallChange.replace(old: old, new: newAction, number: 4).commands == [
            "/usr/sbin/ufw deny proto tcp from any to any port 9340 comment 'tắt'",
        ])
        var newPort = old
        newPort.target = .ports("9341")
        #expect(FirewallChange.replace(old: old, new: newPort, number: 4).commands == [
            "/usr/sbin/ufw insert 4 allow proto tcp from any to any port 9341",
            "/usr/sbin/ufw delete allow proto tcp from any to any port 9340",
        ])
    }

    @Test func inverses() {
        let spec = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))
        let other = FirewallRuleSpec(action: .deny, proto: .tcp, target: .ports("22"))
        #expect(FirewallChange.add(spec, position: .top).inverse == .delete(spec, number: nil))
        #expect(FirewallChange.delete(spec, number: 3).inverse == .add(spec, position: .before(3)))
        #expect(FirewallChange.delete(spec, number: nil).inverse == .add(spec, position: .end))
        #expect(FirewallChange.replace(old: spec, new: other, number: 2).inverse == .replace(old: other, new: spec, number: 2))
        #expect(FirewallChange.setEnabled(true).inverse == .setEnabled(false))
        #expect(FirewallChange.unban("203.0.113.5").inverse == nil)
    }

    @Test func specFromAnAppRuleDropsTheProfilesProtocol() {
        let rule = UFWRulesParser.parse(FirewallFixtures.rulesFiles).rules[2]
        let spec = FirewallRuleSpec(rule)
        #expect(spec == FirewallRuleSpec(action: .allow, proto: .any, target: .app("OpenSSH")))
        #expect(spec?.matches(rule) == true)
    }

    @Test func appProfilesParse() {
        let profiles = FirewallAppProfile.parse("[Samba]\nports=137,138/udp|139,445/tcp\n[DNS]\nports=53\n[Empty]\n")
        #expect(profiles.map(\.name) == ["Samba", "DNS", "Empty"])
        #expect(profiles[0].entries == [.init(ports: "137,138", proto: "udp"), .init(ports: "139,445", proto: "tcp")])
        #expect(profiles[1].entries == [.init(ports: "53", proto: "any")])
    }
}

@Suite struct FirewallReachabilityTests {
    private let mac = FirewallConnection(client: "198.51.100.20", server: "192.0.2.10", serverPort: 22)

    private func rules(_ tuples: [String]) -> [FirewallRule] {
        tuples.compactMap { UFWRulesParser.parseTuple("### tuple ### " + $0, family: $0.contains("::") ? .ipv6 : .ipv4) }
    }

    private func verdict(_ tuples: [String], policy: String = "DROP", enabled: Bool = true, connection: FirewallConnection? = nil) -> FirewallVerdict {
        FirewallReachability.evaluate(rules: rules(tuples), defaultIncoming: policy, enabled: enabled, connection: connection ?? mac).verdict
    }

    @Test func firstMatchWins() {
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .allowed)
        #expect(verdict(["deny any any 0.0.0.0/0 any 198.51.100.0/24 in", "allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .blocked)
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in", "deny any any 0.0.0.0/0 any 198.51.100.0/24 in"]) == .allowed)
        #expect(verdict(["limit tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .allowed)
        #expect(verdict(["reject tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .blocked)
    }

    @Test func fallsBackToTheDefaultPolicy() {
        #expect(verdict(["allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in"]) == .blocked)
        #expect(verdict([], policy: "ACCEPT") == .allowed)
        #expect(verdict([], policy: "REJECT") == .blocked)
    }

    @Test func aDisabledFirewallLetsEverythingIn() {
        #expect(verdict([], enabled: false) == .allowed)
    }

    @Test func matchesSourcesPortsProtocolsAndDestinations() {
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 198.51.100.20 in"]) == .allowed)
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 198.51.100.0/24 in"]) == .allowed)
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 203.0.113.7 in"]) == .blocked)
        #expect(verdict(["allow tcp 20:30 0.0.0.0/0 any 0.0.0.0/0 in"]) == .allowed)
        #expect(verdict(["allow tcp 80,22,443 0.0.0.0/0 any 0.0.0.0/0 in"]) == .allowed)
        #expect(verdict(["allow udp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .blocked)
        #expect(verdict(["allow any 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .allowed)
        #expect(verdict(["allow tcp 22 192.0.2.10 any 0.0.0.0/0 in"]) == .allowed)
        #expect(verdict(["allow tcp 22 192.0.2.99 any 0.0.0.0/0 in"]) == .blocked)
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 out"]) == .blocked)
        #expect(verdict(["route:allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .blocked)
    }

    @Test func doubtfulMatchesLeanTowardsBlocked() {
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in_eth0"]) == .blocked)
        #expect(verdict(["deny tcp 22 0.0.0.0/0 any 0.0.0.0/0 in_eth0", "allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"]) == .blocked)
        #expect(verdict(["allow tcp 22 0.0.0.0/0 1024:65535 0.0.0.0/0 in"]) == .blocked)
    }

    @Test func usesTheRulesOfTheConnectionsFamily() {
        let v6 = FirewallConnection(client: "2001:db8::20", server: "2001:db8::10", serverPort: 22)
        #expect(verdict(["allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in"], connection: v6) == .blocked)
        #expect(verdict(["allow tcp 22 ::/0 any ::/0 in"], connection: v6) == .allowed)
    }

    @Test func noConnectionMeansUnknown() {
        let result = FirewallReachability.evaluate(rules: [], defaultIncoming: "DROP", enabled: true, connection: nil)
        #expect(result.verdict == .unknown)
    }

    @Test func readsSSHConnection() {
        #expect(FirewallConnection(sshConnection: "172.17.0.1 59692 172.17.0.2 22") == FirewallConnection(client: "172.17.0.1", server: "172.17.0.2", serverPort: 22))
        #expect(FirewallConnection(sshConnection: "::ffff:203.0.113.4 5000 ::ffff:192.0.2.1 2222")?.client == "203.0.113.4")
        #expect(FirewallConnection(sshConnection: "") == nil)
        #expect(FirewallConnection(sshConnection: "a b c d") == nil)
    }
}

@Suite struct FirewallPreviewTests {
    private let ssh = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("22"))
    private let web = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("443"))

    private func preview(_ change: FirewallChange, snapshot: FirewallSnapshot = FirewallFixtures.snapshot()) throws(FirewallError) -> FirewallChangePreview {
        try FirewallManager.preview(change, on: snapshot)
    }

    @Test func refusesDeletingTheOnlyWayIn() {
        #expect(throws: FirewallError.wouldLockOut(nil)) { try preview(.delete(ssh, number: 1)) }
    }

    @Test func refusesADenyAboveTheSSHRule() throws {
        let deny = FirewallRuleSpec(action: .deny, target: .any, source: "198.51.100.0/24")
        #expect(throws: FirewallError.self) { try preview(.add(deny, position: .top)) }
        // Below it, the allow still matches first.
        #expect(try preview(.add(deny, position: .end)).after.verdict == .allowed)
    }

    @Test func refusesNarrowingSSHToAnotherAddress() {
        var narrowed = ssh
        narrowed.source = "203.0.113.7"
        #expect(throws: FirewallError.self) { try preview(.replace(old: ssh, new: narrowed, number: 1)) }
    }

    @Test func narrowingToThisMacIsAllowedWithAWarningAndTheSafetyNet() throws {
        var narrowed = ssh
        narrowed.source = "198.51.100.20"
        let result = try preview(.replace(old: ssh, new: narrowed, number: 1))
        #expect(result.after.verdict == .allowed)
        #expect(result.narrowsSSH)
        #expect(result.needsSafetyNet)
    }

    @Test func anUnrelatedRuleNeedsNoSafetyNet() throws {
        let result = try preview(.delete(web, number: 2))
        #expect(!result.needsSafetyNet)
        #expect(!result.narrowsSSH)
        let added = try preview(.add(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("8080")), position: .end))
        #expect(!added.needsSafetyNet)
    }

    @Test func enablingNeedsTheSafetyNetAndIsRefusedWithoutAnSSHRule() throws {
        let off = FirewallFixtures.snapshot(enabled: false)
        #expect(try preview(.setEnabled(true), snapshot: off).needsSafetyNet)
        let onlyWeb = """
            :ufw-user-input - [0:0]
            ### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in
            """
        #expect(throws: FirewallError.self) { try preview(.setEnabled(true), snapshot: FirewallFixtures.snapshot(rules: onlyWeb, enabled: false)) }
        #expect(try !preview(.setEnabled(false)).needsSafetyNet)
    }

    @Test func whileUfwIsOffRuleChangesCantLockAnyoneOut() throws {
        let result = try preview(.delete(ssh, number: 1), snapshot: FirewallFixtures.snapshot(enabled: false))
        #expect(!result.needsSafetyNet)
    }

    @Test func validatesAndNormalizes() throws {
        let raw = FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports(" 8080 "), source: "203.0.113.9/24")
        guard case .add(let spec, _) = try preview(.add(raw, position: .end)).change else {
            Issue.record("not an add")
            return
        }
        #expect(spec.source == "203.0.113.0/24" && spec.target == .ports("8080"))
        #expect(throws: FirewallError.invalid(.invalidSource)) { try preview(.add(FirewallRuleSpec(action: .allow, target: .ports("22"), source: "x"), position: .end)) }
        #expect(throws: FirewallError.invalidPosition) { try preview(.add(web, position: .before(99))) }
        #expect(throws: FirewallError.invalid(.unknownApp("Nginx Full"))) { try preview(.add(FirewallRuleSpec(action: .allow, target: .app("Nginx Full")), position: .end)) }
    }

    @Test func unbanMustNameABannedAddress() throws {
        #expect(try preview(.unban("203.0.113.50")).change == .unban("203.0.113.50"))
        #expect(throws: FirewallError.unknownBan) { try preview(.unban("203.0.113.51")) }
        #expect(throws: FirewallError.unknownBan) { try preview(.unban("203.0.113.0/24")) }
    }

    @Test func simulationUpdatesInPlaceAndPlacesInserts() {
        let rules = UFWRulesParser.parse(FirewallFixtures.simpleRules).rules
        let profiles: [String: FirewallAppProfile] = [:]
        var deny = web
        deny.action = .deny
        let updated = FirewallSimulation.apply(.add(deny, position: .end), to: rules, ipv6Enabled: true, profiles: profiles)
        #expect(updated.count == 4 && updated[1].action == .deny && updated[3].action == .deny)

        let inserted = FirewallSimulation.apply(.add(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("80")), position: .before(2)), to: rules, ipv6Enabled: true, profiles: profiles)
        #expect(inserted.map(\.destinationPort) == ["22", "80", "443", "22", "80", "443"])

        let v4Only = FirewallSimulation.apply(.add(FirewallRuleSpec(action: .allow, proto: .tcp, target: .ports("80"), source: "203.0.113.7"), position: .top), to: rules, ipv6Enabled: true, profiles: profiles)
        #expect(v4Only.map(\.destinationPort) == ["80", "22", "443", "22", "443"])
    }
}

@Suite struct FirewallProbeTests {
    @Test func readsTheProbe() {
        let probe = FirewallProbe.parse(FirewallFixtures.probe())
        #expect(probe.connection == FirewallConnection(client: "198.51.100.20", server: "192.0.2.10", serverPort: 22))
        #expect(probe.hasUFW && probe.hasFail2ban && probe.hasSystemdRun && !probe.hasDocker && !probe.hasFirewalld)
        #expect(probe.enabled && probe.ipv6)
        #expect(probe.defaultIncoming == "DROP" && probe.defaultOutgoing == "ACCEPT" && probe.defaultRouted == "DROP")
        #expect(probe.rulesStamp == "1796913113 3477 1796913113 2762")
        #expect(probe.profiles.map(\.name) == ["OpenSSH"])
    }

    @Test func aServerWithoutUfw() {
        let probe = FirewallProbe.parse("ssh=198.51.100.20 51000 192.0.2.10 22\nhas=firewall-cmd\n--apps--\n")
        #expect(!probe.hasUFW && probe.hasFirewalld)
        #expect(probe.profiles.isEmpty)
    }

    @Test func theProbeScriptHasNoQuoteThatWouldEndItEarly() {
        let script = FirewallProbe.command.dropFirst("/bin/sh -c '".count).dropLast()
        #expect(!script.contains("'"))
    }

    @Test func readsBans() {
        let bans = FirewallBan.parse(FirewallFixtures.bans)
        #expect(bans == [FirewallBan(jail: "sshd", addresses: ["203.0.113.50", "198.51.100.9"]), FirewallBan(jail: "nginx-http-auth", addresses: [])])
        #expect(FirewallBan.parse("[{'sshd': ['203.0.113.5', 'x; reboot']}]") == [FirewallBan(jail: "sshd", addresses: ["203.0.113.5"])])
        #expect(FirewallBan.parse("[]") == [])
        #expect(FirewallBan.parse("ERROR Failed to access socket path") == nil)
    }

    @Test func safetyNetScriptsKeepTheirQuoting() {
        for script in [FirewallSafetyNet.arm(wasEnabled: true, seconds: 120), FirewallSafetyNet.arm(wasEnabled: false, seconds: 120), FirewallSafetyNet.disarm, FirewallSafetyNet.revertNow(wasEnabled: true)] {
            #expect(script.hasPrefix("/bin/sh -c '") && script.hasSuffix("'"))
            #expect(script.filter { $0 == "'" }.count == 2)
        }
        #expect(FirewallSafetyNet.arm(wasEnabled: false, seconds: 120).contains("/usr/sbin/ufw --force disable"))
        #expect(FirewallSafetyNet.arm(wasEnabled: true, seconds: 120).contains("/usr/sbin/ufw reload"))
    }
}

@Suite struct SudoPromptWatcherTests {
    @Test func sendsOnceThenTreatsASecondPromptAsRejection() {
        var watcher = SudoPromptWatcher()
        let prompt = Data(SudoPromptWatcher.prompt.utf8)
        #expect(watcher.consume(prompt.prefix(5)) == .none)
        #expect(watcher.consume(prompt.dropFirst(5)) == .sendPassword)
        #expect(watcher.consume(Data("Sorry, try again.\n".utf8)) == .none)
        #expect(watcher.consume(prompt) == .rejected)
    }

    @Test func noPromptNoPassword() {
        var watcher = SudoPromptWatcher()
        #expect(watcher.consume(Data("ERROR: Bad port\n".utf8)) == .none)
        #expect(watcher.visibleStderr == "ERROR: Bad port\n")
    }

    @Test func promptsAreRemovedFromWhatTheUserSees() {
        var watcher = SudoPromptWatcher()
        _ = watcher.consume(Data((SudoPromptWatcher.prompt + "deploy is not in the sudoers file.\n").utf8))
        #expect(watcher.visibleStderr == "deploy is not in the sudoers file.\n")
    }
}
