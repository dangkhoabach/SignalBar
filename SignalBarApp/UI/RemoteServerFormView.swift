import SignalBarCore
import SwiftUI

/// Add/edit sheet for a `RemoteServer`. A private key is
/// the recommended auth method, password is a supported fallback — both get
/// identical Keychain protection (see `KeychainStore`), so this view doesn't
/// treat one as "less safe" to store, only nudges the user's choice.
struct RemoteServerFormView: View {
    enum Mode {
        case add
        case edit(RemoteServer)
    }

    let mode: Mode
    /// The last argument is a sudo password the user typed, to store.
    let onSave: (NewRemoteServerInput, String?) -> Void
    let onUpdate: (RemoteServer, SSHAuthCredential?, String?) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var username: String
    @State private var groupTag: String
    @State private var monitoringEnabled: Bool
    @State private var authMethod: RemoteAuthMethod
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var password: String = ""
    @State private var sudoMode: RemoteSudoMode
    @State private var sudoPassword: String = ""

    /// `prefill` starts an Add sheet with a name and host, as a Network
    /// device's "Add to Server Manager" does.
    init(
        mode: Mode,
        prefill: AppNavigationState.Prefill? = nil,
        onSave: @escaping (NewRemoteServerInput, String?) -> Void = { _, _ in },
        onUpdate: @escaping (RemoteServer, SSHAuthCredential?, String?) -> Void = { _, _, _ in }
    ) {
        self.mode = mode
        self.onSave = onSave
        self.onUpdate = onUpdate
        let server: RemoteServer? = if case .edit(let existing) = mode { existing } else { nil }
        _name = State(initialValue: server?.name ?? prefill?.name ?? "")
        _host = State(initialValue: server?.host ?? prefill?.address ?? "")
        _portText = State(initialValue: String(server?.port ?? 22))
        _username = State(initialValue: server?.username ?? "")
        _groupTag = State(initialValue: server?.groupTag ?? "")
        _monitoringEnabled = State(initialValue: server?.monitoringEnabled ?? false)
        _authMethod = State(initialValue: server?.authMethod ?? .privateKey)
        _sudoMode = State(initialValue: server?.sudoMode ?? .passwordless)
    }

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var port: Int? {
        guard let value = Int(portText), (1...65535).contains(value) else { return nil }
        return value
    }

    /// Editing an existing server never *requires* re-entering the
    /// credential (leaving the field blank keeps the one already in
    /// Keychain) — only adding a new one does.
    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty,
              !host.trimmingCharacters(in: .whitespaces).isEmpty,
              !username.trimmingCharacters(in: .whitespaces).isEmpty,
              port != nil
        else { return false }

        if isEditing { return true }
        if sudoMode == .password, sudoPassword.isEmpty { return false }

        switch authMethod {
        case .privateKey: return !privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .password: return !password.isEmpty
        }
    }

    private var newCredentialIfProvided: SSHAuthCredential? {
        switch authMethod {
        case .privateKey:
            let trimmed = privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return .privateKey(pem: trimmed, passphrase: passphrase.isEmpty ? nil : passphrase)
        case .password:
            guard !password.isEmpty else { return nil }
            return .password(password)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name", text: $name)
                    TextField("Host", text: $host, prompt: Text("1.2.3.4 or example.com"))
                    TextField("Port", text: $portText)
                    TextField("Username", text: $username, prompt: Text("root"))
                    TextField("Group (optional)", text: $groupTag)
                }
                Section("Monitoring") {
                    Toggle("Watch CPU, RAM and disk", isOn: $monitoringEnabled)
                    // Off by default and per server on purpose: a server was
                    // added here to be managed by hand, and putting it on a
                    // timer means a scheduled SSH connection every few
                    // minutes. That is worth opting into rather than
                    // inheriting from a global setting.
                    Text("Connects every few minutes to read this server's usage, and alerts when it crosses the thresholds in Settings. Leave off to only reach this server when you ask.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Authentication") {
                    Picker("Method", selection: $authMethod) {
                        Text("Private key (recommended)").tag(RemoteAuthMethod.privateKey)
                        Text("Password").tag(RemoteAuthMethod.password)
                    }
                    .pickerStyle(.segmented)

                    if isEditing {
                        Text("Leave blank to keep the credential already stored in Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    switch authMethod {
                    case .privateKey:
                        TextEditor(text: $privateKeyPEM)
                            .font(.system(.caption, design: .monospaced))
                            .frame(height: 100)
                        SecureField("Passphrase (optional)", text: $passphrase)
                    case .password:
                        SecureField("Password", text: $password)
                    }
                }
                sudoSection
                Section {
                    Text("The credential is stored in Keychain (unlocked-device-only, never synced to iCloud) — never in the app's database.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            // A macOS sheet drops every toolbar placement except the two
            // action buttons, so the symbol has to live inside the title.
            // It is the sidebar symbol for this section, so the sheet says
            // what kind of thing it edits at a glance. Two literal `Text`s
            // rather than one with a ternary inside: only literals localize.
            .navigationTitle(
                Text(Image(systemName: "server.rack")) + Text(verbatim: "  ")
                    + (isEditing ? Text("Edit Server") : Text("Add Server"))
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Add") { save() }
                        .disabled(!isValid)
                }
            }
        }
        .frame(width: 460, height: 560)
    }

    /// How SignalBar runs `sudo` on this server: for the Firewall tab and
    /// for the service and nginx actions.
    private var sudoSection: some View {
        Section {
            Picker("sudo", selection: $sudoMode) {
                Text("No password needed").tag(RemoteSudoMode.passwordless)
                Text("Asks for a password").tag(RemoteSudoMode.password)
            }
            switch sudoMode {
            case .passwordless:
                Text("For servers whose sudoers lets this user run the commands without a password.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .password:
                SecureField("sudo password", text: $sudoPassword)
                Text(isEditing
                     ? "Leave blank to keep the stored one. It's kept in Keychain and sent to sudo only when sudo asks for it, never on a command line."
                     : "Kept in Keychain and sent to sudo only when sudo asks for it, never on a command line.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if #unavailable(macOS 15) {
                    Text("Sending a sudo password needs macOS 15 or later.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text("sudo")
        }
    }

    private func save() {
        guard let port else { return }
        let trimmedGroup = groupTag.trimmingCharacters(in: .whitespaces)

        switch mode {
        case .add:
            guard let credential = newCredentialIfProvided else { return }
            onSave(NewRemoteServerInput(
                name: name.trimmingCharacters(in: .whitespaces),
                host: host.trimmingCharacters(in: .whitespaces),
                port: port,
                username: username.trimmingCharacters(in: .whitespaces),
                credential: credential,
                groupTag: trimmedGroup.isEmpty ? nil : trimmedGroup,
                monitoringEnabled: monitoringEnabled,
                sudoMode: sudoMode
            ), sudoMode == .password ? sudoPassword : nil)
        case .edit(var server):
            server.name = name.trimmingCharacters(in: .whitespaces)
            server.host = host.trimmingCharacters(in: .whitespaces)
            server.port = port
            server.username = username.trimmingCharacters(in: .whitespaces)
            server.groupTag = trimmedGroup.isEmpty ? nil : trimmedGroup
            server.monitoringEnabled = monitoringEnabled
            server.sudoMode = sudoMode
            onUpdate(server, newCredentialIfProvided, sudoMode == .password && !sudoPassword.isEmpty ? sudoPassword : nil)
        }
        dismiss()
    }
}
