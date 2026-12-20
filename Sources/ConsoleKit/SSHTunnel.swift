import Foundation

/// A local SSH port-forward: `ssh -N -L 127.0.0.1:localPort:remoteHost:remotePort`.
/// Used to reach a VNC/SPICE server (or a guest port) that is only reachable
/// from the libvirt host.
public final class SSHTunnel {
    public let localPort: Int
    private let process = Process()
    private let stderrPipe = Pipe()
    private let stderrLock = NSLock()
    private var stderrText = ""
    private let sshHost: String
    private let sshUser: String?
    private let sshPort: Int?
    private let remoteHost: String
    private let remotePort: Int

    public init(sshHost: String, sshUser: String?, sshPort: Int?,
                remoteHost: String, remotePort: Int) throws {
        guard let free = Self.freeLocalPort() else {
            throw NSError(domain: "SSHTunnel", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No free local port available"])
        }
        self.localPort = free
        self.sshHost = sshHost
        self.sshUser = sshUser
        self.sshPort = sshPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }

    public func start() throws {
        // IPv6 literals must be bracketed inside the -L spec.
        let target = remoteHost.contains(":") && !remoteHost.hasPrefix("[")
            ? "[\(remoteHost)]" : remoteHost
        var args = [
            "-N",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=30",
            // Never prompt: there is no terminal, so ssh would only fail later.
            "-o", "BatchMode=yes",
            // A user's ControlMaster setup would host the forward inside the
            // shared master, where terminating this process doesn't remove it.
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-L", "127.0.0.1:\(localPort):\(target):\(remotePort)",
        ]
        if let sshPort { args += ["-p", "\(sshPort)"] }
        args.append(sshUser.map { "\($0)@\(sshHost)" } ?? sshHost)

        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
                handle.readabilityHandler = nil
                return
            }
            self.stderrLock.lock()
            self.stderrText = String((self.stderrText + text).suffix(2000))
            self.stderrLock.unlock()
        }
        try process.run()
        SSHTunnelRegistry.shared.add(self)
    }

    /// Polls the forwarded local port until it accepts a connection, or throws
    /// on timeout. Cancelling the calling task stops the tunnel.
    public func waitUntilReady(timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        do {
            while Date() < deadline {
                if !process.isRunning {
                    // Let the stderr handler drain ssh's last words.
                    try await Task.sleep(for: .milliseconds(100))
                    throw NSError(domain: "SSHTunnel", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: exitMessage()])
                }
                if Self.canConnect(port: localPort) { return }
                try await Task.sleep(for: .milliseconds(150))
            }
        } catch {
            stop()
            throw error
        }
        stop()
        throw NSError(domain: "SSHTunnel", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "Timed out establishing SSH tunnel to \(sshHost)"])
    }

    private func exitMessage() -> String {
        stderrLock.lock()
        let err = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        stderrLock.unlock()
        let lastLine = err.split(separator: "\n").last.map(String.init) ?? ""
        if lastLine.isEmpty {
            return "SSH tunnel exited (status \(process.terminationStatus)). Check SSH keys/host."
        }
        return "SSH tunnel to \(sshHost) failed: \(lastLine)"
    }

    public var isRunning: Bool { process.isRunning }

    public func stop() {
        if process.isRunning { process.terminate() }
        SSHTunnelRegistry.shared.remove(self)
    }

    /// Terminates every tunnel this process started. `ssh` children aren't
    /// killed when the app exits, so console and port-forward tunnels would
    /// otherwise linger (kept alive by ServerAliveInterval) after ⌘Q.
    public static func stopAll() {
        SSHTunnelRegistry.shared.stopAll()
    }

    deinit {
        if process.isRunning { process.terminate() }
        stderrPipe.fileHandleForReading.readabilityHandler = nil
    }

    // MARK: - POSIX helpers

    /// Reserves an ephemeral port by binding to it, then releases it for `ssh`.
    private static func freeLocalPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // let the kernel pick
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard got == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }
}

/// Weak registry of live tunnels so they can all be stopped at app exit.
private final class SSHTunnelRegistry: @unchecked Sendable {
    static let shared = SSHTunnelRegistry()
    private let lock = NSLock()
    private var tunnels: [ObjectIdentifier: WeakTunnel] = [:]

    private struct WeakTunnel { weak var tunnel: SSHTunnel? }

    func add(_ t: SSHTunnel) {
        lock.lock(); defer { lock.unlock() }
        tunnels[ObjectIdentifier(t)] = WeakTunnel(tunnel: t)
        tunnels = tunnels.filter { $0.value.tunnel != nil }
    }

    func remove(_ t: SSHTunnel) {
        lock.lock(); defer { lock.unlock() }
        tunnels.removeValue(forKey: ObjectIdentifier(t))
    }

    func stopAll() {
        lock.lock()
        let live = tunnels.values.compactMap(\.tunnel)
        tunnels.removeAll()
        lock.unlock()
        live.forEach { $0.stop() }
    }
}
