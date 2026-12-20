import Foundation

/// The libvirt drivers this app can manage. It is a QEMU/KVM client: the
/// bundled libvirt has only the remote and test drivers, and the console,
/// wizard and hardware editor all speak QEMU — so Xen/LXC/bhyve are not
/// offered (a raw URI is still accepted for anything unusual).
enum Hypervisor: String, CaseIterable, Identifiable, Hashable {
    case qemuSystem  = "QEMU/KVM"
    case qemuSession = "QEMU/KVM user session"

    var id: String { rawValue }
    var driver: String { "qemu" }
    var path: String { self == .qemuSession ? "session" : "system" }
}

/// Remote transports the bundled libvirt client supports. libssh/libssh2 and
/// SASL are not compiled in, and a Mac has no local libvirtd, so every
/// connection is remote over one of these.
enum Transport: String, CaseIterable, Identifiable, Hashable {
    case ssh = "ssh"
    case tls = "tls"
    case tcp = "tcp"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .ssh: return "SSH"
        case .tls: return "TLS (x509 certificates)"
        case .tcp: return "TCP (unencrypted)"
        }
    }

    var defaultPort: Int {
        switch self {
        case .ssh: return 22
        case .tls: return 16514
        case .tcp: return 16509
        }
    }
}

/// A saved libvirt connection target. Builds a libvirt URI from its parts, or
/// uses `customURI` verbatim (e.g. `test:///default`).
struct ConnectionConfig: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var driver: String = "qemu"     // qemu, xen, lxc…
    var transport: String? = "ssh"  // ssh, tls, tcp; nil = local
    var user: String?
    var host: String?
    var port: Int?
    var path: String = "system"     // system | session | default
    var customURI: String?
    var autoconnect: Bool = false

    /// The libvirt connection URI.
    var uri: String {
        if let customURI, !customURI.isEmpty { return customURI }
        var scheme = driver
        if let transport, !transport.isEmpty { scheme += "+\(transport)" }
        var s = "\(scheme)://"
        if let user, !user.isEmpty { s += "\(user)@" }
        if let host, !host.isEmpty { s += host }
        if let port { s += ":\(port)" }
        s += "/\(path)"
        return s
    }

    /// Transport/host/user/port as actually used — parsed from `customURI`
    /// when the connection was entered as a raw URI, so consoles and port
    /// forwards still get an SSH tunnel for `qemu+ssh://user@host:port/system`.
    var effectiveTransport: String? {
        guard let parsed = parsedCustomURI else { return transport }
        let parts = (parsed.scheme ?? "").split(separator: "+", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : nil
    }
    var effectiveHost: String? {
        guard let parsed = parsedCustomURI else { return host?.isEmpty == false ? host : nil }
        return parsed.host?.isEmpty == false ? parsed.host : nil
    }
    var effectiveUser: String? {
        guard let parsed = parsedCustomURI else { return user?.isEmpty == false ? user : nil }
        return parsed.user?.isEmpty == false ? parsed.user : nil
    }
    var effectivePort: Int? { parsedCustomURI.map { $0.port } ?? port }

    private var parsedCustomURI: URLComponents? {
        guard let customURI, !customURI.isEmpty else { return nil }
        return URLComponents(string: customURI)
    }

    /// Host used for SSH tunnelling the console (nil for non-SSH transports).
    var sshHost: String? { effectiveTransport == "ssh" ? effectiveHost : nil }
    var sshUser: String? { effectiveUser }
    var sshPort: Int? { effectivePort }

    /// The built-in `test:///default` connection cannot be removed.
    var isBuiltIn: Bool { customURI == "test:///default" }

    static let testDriver = ConnectionConfig(
        name: "Local test driver",
        driver: "test",
        transport: nil,
        path: "default",
        customURI: "test:///default",
        autoconnect: true)

    // Tolerant decoding so connection files written before a field existed still load.
    enum CodingKeys: String, CodingKey {
        case id, name, driver, transport, user, host, port, path, customURI, autoconnect
    }

    init(id: UUID = UUID(), name: String, driver: String = "qemu",
         transport: String? = "ssh", user: String? = nil, host: String? = nil,
         port: Int? = nil, path: String = "system", customURI: String? = nil,
         autoconnect: Bool = false) {
        self.id = id; self.name = name; self.driver = driver; self.transport = transport
        self.user = user; self.host = host; self.port = port; self.path = path
        self.customURI = customURI; self.autoconnect = autoconnect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        driver = try c.decodeIfPresent(String.self, forKey: .driver) ?? "qemu"
        transport = try c.decodeIfPresent(String.self, forKey: .transport)
        user = try c.decodeIfPresent(String.self, forKey: .user)
        host = try c.decodeIfPresent(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? "system"
        customURI = try c.decodeIfPresent(String.self, forKey: .customURI)
        autoconnect = try c.decodeIfPresent(Bool.self, forKey: .autoconnect) ?? false
    }
}
