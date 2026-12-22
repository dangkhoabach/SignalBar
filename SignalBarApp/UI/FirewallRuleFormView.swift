import SignalBarCore
import SwiftUI

/// Add or edit one UFW rule. There is no command box: the fields build a
/// `FirewallRuleSpec`, and the sheet shows the exact command it will run and
/// what the change does to SSH from this Mac before anything is sent.
struct FirewallRuleFormView: View {
    private enum TargetKind: Hashable {
        case ports, app, any
    }

    private enum SourceKind: Hashable {
        case anywhere, address, thisMac
    }

    private enum PositionKind: Hashable {
        case end, top, before
    }

    let viewModel: FirewallViewModel
    let editing: FirewallRuleRow?

    @Environment(\.dismiss) private var dismiss

    @State private var action: FirewallRuleAction
    @State private var targetKind: TargetKind
    @State private var ports: String
    @State private var proto: FirewallProtocol
    @State private var app: String
    @State private var sourceKind: SourceKind
    @State private var address: String
    @State private var comment: String
    @State private var positionKind: PositionKind = .end
    @State private var positionChosen = false
    @State private var beforeNumber: Int

    init(viewModel: FirewallViewModel, editing: FirewallRuleRow?) {
        self.viewModel = viewModel
        self.editing = editing
        let spec = editing.flatMap { FirewallRuleSpec($0.rule) }
        let profiles = viewModel.snapshot?.probe.profiles.map(\.name).sorted() ?? []
        _action = State(initialValue: spec?.action ?? .allow)
        _proto = State(initialValue: spec?.proto ?? .tcp)
        _comment = State(initialValue: spec?.comment ?? "")
        switch spec?.target {
        case .app(let name)?:
            _targetKind = State(initialValue: .app)
            _app = State(initialValue: name)
            _ports = State(initialValue: "")
        case .any?:
            _targetKind = State(initialValue: .any)
            _app = State(initialValue: profiles.first ?? "")
            _ports = State(initialValue: "")
        case .ports(let value)?:
            _targetKind = State(initialValue: .ports)
            _app = State(initialValue: profiles.first ?? "")
            _ports = State(initialValue: value)
        case nil:
            _targetKind = State(initialValue: .ports)
            _app = State(initialValue: profiles.first ?? "")
            _ports = State(initialValue: "")
        }
        let source = spec?.source ?? "any"
        if source == "any" {
            _sourceKind = State(initialValue: .anywhere)
            _address = State(initialValue: "")
        } else if let mine = viewModel.myAddress, FirewallViewModel.canonical(source) == FirewallViewModel.canonical(mine) {
            _sourceKind = State(initialValue: .thisMac)
            _address = State(initialValue: "")
        } else {
            _sourceKind = State(initialValue: .address)
            _address = State(initialValue: source)
        }
        _beforeNumber = State(initialValue: viewModel.rows.first?.number ?? 1)
    }

    private var profiles: [String] {
        viewModel.snapshot?.probe.profiles.map(\.name).sorted() ?? []
    }

    private var spec: FirewallRuleSpec {
        let target: FirewallRuleSpec.Target = switch targetKind {
        case .ports: .ports(ports.trimmingCharacters(in: .whitespaces))
        case .app: .app(app)
        case .any: .any
        }
        let source = switch sourceKind {
        case .anywhere: "any"
        case .address: address.trimmingCharacters(in: .whitespaces)
        case .thisMac: viewModel.myAddress ?? ""
        }
        return FirewallRuleSpec(
            action: action, proto: targetKind == .app ? .any : proto, target: target,
            source: source, comment: comment.trimmingCharacters(in: .whitespaces)
        )
    }

    /// New deny and reject rules go first by default, because the first
    /// rule that matches decides; allow and limit go last.
    private var position: FirewallPosition {
        let kind = positionChosen ? positionKind : (action == .deny || action == .reject ? .top : .end)
        switch kind {
        case .end: return .end
        case .top: return .top
        case .before: return .before(beforeNumber)
        }
    }

    private var change: FirewallChange {
        if let editing, let old = FirewallRuleSpec(editing.rule) {
            return .replace(old: old, new: spec, number: editing.number)
        }
        return .add(spec, position: position)
    }

    private var isUnchanged: Bool {
        guard let editing, let old = FirewallRuleSpec(editing.rule) else { return false }
        var new = spec
        new.source = FirewallAddress(new.source)?.canonical ?? new.source
        return new == old
    }

    var body: some View {
        let result = viewModel.preview(change)
        NavigationStack {
            Form {
                Section {
                    summaryRow
                    if editing == nil {
                        presets
                    }
                }
                Section("What happens") {
                    Picker("Action", selection: $action) {
                        Text("Allow").tag(FirewallRuleAction.allow)
                        Text("Limit").tag(FirewallRuleAction.limit)
                        Text("Deny").tag(FirewallRuleAction.deny)
                        Text("Reject").tag(FirewallRuleAction.reject)
                    }
                    .pickerStyle(.segmented)
                    .tint(Theme.accentFill)
                    Text(actionHelp).font(.caption).foregroundStyle(.secondary)
                }
                Section("To this server") {
                    Picker("Applies to", selection: $targetKind) {
                        Text("Ports").tag(TargetKind.ports)
                        Text("App profile").tag(TargetKind.app)
                        Text("Any port").tag(TargetKind.any)
                    }
                    switch targetKind {
                    case .ports:
                        TextField("Ports", text: $ports, prompt: Text("22, 80,443 or 8000:8100"))
                        protocolPicker
                    case .app:
                        if profiles.isEmpty {
                            Text("The server has no app profiles.").foregroundStyle(.secondary)
                        } else {
                            Picker("App profile", selection: $app) {
                                ForEach(profiles, id: \.self) { Text(verbatim: $0).tag($0) }
                            }
                            if let profile = viewModel.snapshot?.profilesByName[app] {
                                Text(verbatim: profile.entries.map { $0.proto.isEmpty ? $0.ports : "\($0.ports)/\($0.proto)" }.joined(separator: ", "))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    case .any:
                        protocolPicker
                    }
                }
                Section("From") {
                    Picker("Source", selection: $sourceKind) {
                        Text("Anywhere").tag(SourceKind.anywhere)
                        Text("Address or network").tag(SourceKind.address)
                        Text("This Mac").tag(SourceKind.thisMac).disabled(viewModel.myAddress == nil)
                    }
                    switch sourceKind {
                    case .anywhere:
                        EmptyView()
                    case .address:
                        TextField("Address", text: $address, prompt: Text("203.0.113.7 or 198.51.100.0/24"))
                    case .thisMac:
                        thisMacNote
                    }
                }
                Section {
                    TextField("Comment", text: $comment, prompt: Text("What it's for, shown in the list"))
                }
                if editing == nil {
                    Section {
                        Picker("Position", selection: Binding(
                            get: { positionChosen ? positionKind : (action == .deny || action == .reject ? .top : .end) },
                            set: { positionKind = $0; positionChosen = true }
                        )) {
                            Text("At the end").tag(PositionKind.end)
                            Text("At the top").tag(PositionKind.top)
                            Text("Before rule…").tag(PositionKind.before).disabled(viewModel.rows.isEmpty)
                        }
                        if positionChosen, positionKind == .before {
                            Picker("Before rule", selection: $beforeNumber) {
                                ForEach(viewModel.rows) { row in
                                    Text(verbatim: "#\(row.number)  \(FirewallLabels.summary(row.rule))").tag(row.number)
                                }
                            }
                        }
                    } header: {
                        Text("Order")
                    } footer: {
                        Text("The first rule that matches decides. Deny and Reject go to the top unless you choose otherwise.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                previewSection(result)
            }
            .formStyle(.grouped)
            .navigationTitle(
                Text(Image(systemName: "shield.lefthalf.filled")) + Text(verbatim: "  ")
                    + (editing == nil ? Text("Add Rule") : Text("Edit Rule"))
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing == nil ? "Add" : "Save") {
                        guard case .success(let preview)? = result else { return }
                        viewModel.apply(preview.change)
                        dismiss()
                    }
                    .disabled(isUnchanged || (try? result?.get()) == nil || viewModel.isBusy)
                }
            }
        }
        .frame(width: 560, height: 680)
    }

    /// The rule as it reads in the list, updated while typing.
    private var summaryRow: some View {
        let current = spec
        let target: String = switch current.target {
        case .ports(let value):
            value.isEmpty ? "…" : (current.proto == .any ? value : value + "/" + current.proto.rawValue)
        case .app(let name): name.isEmpty ? "…" : name
        case .any: current.proto == .any ? AppLocale.string("Any port") : AppLocale.string("Any port") + "/" + current.proto.rawValue
        }
        let source = current.source == "any" ? AppLocale.string("Anywhere") : (current.source.isEmpty ? "…" : current.source)
        return HStack(spacing: 8) {
            StatusPill(actionTitle, tone: actionTone)
            Text(verbatim: target).font(.body.monospaced()).lineLimit(1)
            Text("from").foregroundStyle(.secondary)
            Text(verbatim: source).font(.body.monospaced()).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    /// One click for the ports most servers open.
    private var presets: some View {
        HStack(spacing: 6) {
            Text("Common:").font(.caption).foregroundStyle(.secondary)
            presetButton("SSH", ports: "22")
            presetButton("HTTP", ports: "80")
            presetButton("HTTPS", ports: "443")
            presetButton("Web", ports: "80,443")
            if !profiles.isEmpty {
                Menu("App Profile") {
                    ForEach(profiles, id: \.self) { name in
                        Button(name) {
                            targetKind = .app
                            app = name
                        }
                    }
                }
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private func presetButton(_ title: String, ports value: String) -> some View {
        Button {
            targetKind = .ports
            ports = value
            proto = .tcp
        } label: {
            Text(verbatim: title)
        }
        .help(Text(verbatim: value + "/tcp"))
    }

    private var actionTitle: LocalizedStringKey {
        switch action {
        case .allow: "Allow"
        case .limit: "Limit"
        case .deny: "Deny"
        case .reject: "Reject"
        }
    }

    private var actionTone: StatusPill.Tone {
        switch action {
        case .allow: .good
        case .limit: .accent
        case .deny: .bad
        case .reject: .warning
        }
    }

    private var protocolPicker: some View {
        Picker("Protocol", selection: $proto) {
            Text("TCP").tag(FirewallProtocol.tcp)
            Text("UDP").tag(FirewallProtocol.udp)
            Text("TCP and UDP").tag(FirewallProtocol.any)
        }
    }

    private var actionHelp: LocalizedStringKey {
        switch action {
        case .allow: "Lets matching connections in."
        case .limit: "Lets connections in, but refuses an address that opens 6 or more in 30 seconds. Good for SSH."
        case .deny: "Drops matching connections without an answer."
        case .reject: "Refuses matching connections and tells the sender."
        }
    }

    @ViewBuilder
    private var thisMacNote: some View {
        if let mine = viewModel.myAddress {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: mine).font(.body.monospaced())
                Text("The address the server sees this Mac's SSH connection come from.")
                    .font(.caption).foregroundStyle(.secondary)
                let publics = viewModel.currentPublicAddresses
                if !publics.isEmpty, !publics.map(FirewallViewModel.canonical).contains(FirewallViewModel.canonical(mine)) {
                    Text("It isn't this Mac's public address (\(publics.joined(separator: ", "))): the connection goes through a VPN or a private network.")
                        .font(.caption).foregroundStyle(Theme.warning)
                }
            }
        }
    }

    @ViewBuilder
    private func previewSection(_ result: Result<FirewallChangePreview, FirewallError>?) -> some View {
        // Nothing typed yet: not worth an error.
        if case .failure(.invalid(.emptyPorts))? = result {
            EmptyView()
        } else {
            Section("Will run") { previewContent(result) }
        }
    }

    @ViewBuilder
    private func previewContent(_ result: Result<FirewallChangePreview, FirewallError>?) -> some View {
        switch result {
        case .success(let preview):
            if preview.narrowsSSH {
                Label("SSH from this Mac will only get in through this address. If it changes, SignalBar can't reach the server any more.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.warning)
            }
            Text(verbatim: preview.change.commands.map { "sudo " + FirewallViewModel.shortUFW($0) }.joined(separator: "\n"))
                .font(.callout.monospaced())
                .textSelection(.enabled)
            if preview.needsSafetyNet {
                Label {
                    Text(verbatim: FirewallLabels.safetyNetNote(hasSystemdRun: viewModel.snapshot?.probe.hasSystemdRun == true))
                } icon: {
                    Image(systemName: "arrow.uturn.backward.circle")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if case .replace = preview.change, !preview.change.updatesInPlace {
                Text("The new rule goes in first, then the old one is deleted: if something fails in between, there is one rule too many, never one missing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .failure(let error):
            Label(FirewallViewModel.message(for: error), systemImage: "xmark.octagon.fill")
                .font(.callout).foregroundStyle(Theme.bad)
        case nil:
            EmptyView()
        }
    }
}
