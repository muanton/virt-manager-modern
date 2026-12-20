import SwiftUI

/// Add or edit a libvirt connection — modelled on virt-manager's
/// "Add Connection" dialog, trimmed to what a Mac client can actually reach:
/// a remote QEMU/KVM host over SSH (default), TLS or plain TCP. A raw URI is
/// the escape hatch for anything else.
struct ConnectionEditorSheet: View {
    /// The connection being edited, or `nil` to create a new one.
    var existing: ConnectionConfig?
    var onSave: (ConnectionConfig) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var hypervisor: Hypervisor = .qemuSystem
    @State private var transport: Transport = .ssh
    @State private var user = ""
    @State private var host = ""
    @State private var portText = ""
    @State private var autoconnect = true
    @State private var useCustomURI = false
    @State private var customURI = ""

    private var isEditing: Bool { existing != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isEditing ? "Edit Connection" : "New Connection")
                .font(.title2).bold()
                .padding([.top, .horizontal])

            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text(defaultName))
                    Toggle("Enter a libvirt URI instead", isOn: $useCustomURI)
                }

                if useCustomURI {
                    Section {
                        TextField("URI", text: $customURI,
                                  prompt: Text("qemu+ssh://user@host/system"))
                            .autocorrectionDisabled()
                    } header: {
                        Text("URI")
                    } footer: {
                        Text("Supported transports: qemu+ssh, qemu+tls, qemu+tcp. "
                             + "Local URIs (qemu:///system) don't work — macOS has no libvirt daemon.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        Picker("Hypervisor", selection: $hypervisor) {
                            ForEach(Hypervisor.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("Method", selection: $transport) {
                            ForEach(Transport.allCases) { Text($0.label).tag($0) }
                        }
                        TextField("Hostname", text: $host, prompt: Text("server.example.com"))
                            .autocorrectionDisabled()
                        TextField("Username", text: $user,
                                  prompt: Text(transport == .ssh ? "from ~/.ssh/config" : "optional"))
                            .autocorrectionDisabled()
                        TextField("Port", text: $portText, prompt: Text("\(transport.defaultPort)"))
                    } header: {
                        Text("Remote Host")
                    } footer: {
                        transportHint
                    }
                }

                Section {
                    Toggle("Connect automatically on launch", isOn: $autoconnect)
                    LabeledContent("Resulting URI", value: builtConfig.uri)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let validationMessage {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "Save" : "Connect") {
                    onSave(builtConfig)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 500)
        .onAppear(perform: loadExisting)
    }

    @ViewBuilder private var transportHint: some View {
        Group {
            switch transport {
            case .ssh:
                Text("Uses /usr/bin/ssh with your keys, ssh-agent and ~/.ssh/config. "
                     + "The host key must already be trusted and keys must not prompt for a "
                     + "passphrase (add them with `ssh-add --apple-use-keychain`).")
            case .tls:
                Text("Reads cacert.pem, clientcert.pem and clientkey.pem from ~/.pki/libvirt/. "
                     + "Consoles connect straight to the host, so its graphics must listen on a "
                     + "reachable address.")
            case .tcp:
                Text("No encryption and no authentication (this client has no SASL): only "
                     + "for trusted networks with auth_tcp = \"none\" on the host.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: - Derived

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespaces) }
    private var trimmedUser: String { user.trimmingCharacters(in: .whitespaces) }
    private var trimmedURI: String { customURI.trimmingCharacters(in: .whitespaces) }
    private var trimmedPort: String { portText.trimmingCharacters(in: .whitespaces) }

    private var defaultName: String {
        if useCustomURI { return trimmedURI.isEmpty ? "Connection" : trimmedURI }
        return trimmedHost.isEmpty ? "Remote host" : trimmedHost
    }

    private var parsedPort: Int? {
        guard let p = Int(trimmedPort), (1...65535).contains(p) else { return nil }
        return p
    }

    private var validationMessage: String? {
        if useCustomURI {
            guard !trimmedURI.isEmpty else { return nil }
            if !trimmedURI.contains("://") { return "Not a libvirt URI." }
            if trimmedURI.hasPrefix("test://") { return nil }
            let scheme = trimmedURI.components(separatedBy: "://").first ?? ""
            if !scheme.contains("+") {
                return "Local connections don't work on macOS — use qemu+ssh://host/system."
            }
            if scheme.hasSuffix("+libssh") || scheme.hasSuffix("+libssh2") {
                return "libssh transports aren't built into this app — use qemu+ssh."
            }
            return nil
        }
        if !trimmedPort.isEmpty, parsedPort == nil { return "Port must be a number from 1 to 65535." }
        if trimmedHost.contains(" ") || trimmedHost.contains("/") { return "Hostname looks invalid." }
        return nil
    }

    private var isValid: Bool {
        if useCustomURI { return !trimmedURI.isEmpty && validationMessage == nil }
        return !trimmedHost.isEmpty && validationMessage == nil
    }

    private var builtConfig: ConnectionConfig {
        let id = existing?.id ?? UUID()
        let finalName = name.trimmingCharacters(in: .whitespaces).isEmpty
            ? defaultName : name.trimmingCharacters(in: .whitespaces)

        if useCustomURI {
            return ConnectionConfig(id: id, name: finalName,
                                    customURI: trimmedURI, autoconnect: autoconnect)
        }
        return ConnectionConfig(
            id: id,
            name: finalName,
            driver: hypervisor.driver,
            transport: transport.rawValue,
            user: trimmedUser.isEmpty ? nil : trimmedUser,
            host: trimmedHost.isEmpty ? nil : trimmedHost,
            port: parsedPort,
            path: hypervisor.path,
            customURI: nil,
            autoconnect: autoconnect)
    }

    // MARK: - Populate fields when editing

    private func loadExisting() {
        guard let c = existing else { return }
        name = c.name
        autoconnect = c.autoconnect

        // Anything the structured form can't express (raw URIs, or drivers /
        // transports / local connections from older versions) is shown as a
        // URI so it stays editable instead of being silently rewritten.
        let transportKnown = c.transport.flatMap(Transport.init(rawValue:))
        let structured = c.customURI?.isEmpty != false
            && c.driver == "qemu"
            && transportKnown != nil
            && c.host?.isEmpty == false
        guard structured, let transportKnown else {
            useCustomURI = true
            customURI = c.uri
            return
        }
        hypervisor = c.path == "session" ? .qemuSession : .qemuSystem
        transport = transportKnown
        user = c.user ?? ""
        host = c.host ?? ""
        portText = c.port.map(String.init) ?? ""
    }
}
