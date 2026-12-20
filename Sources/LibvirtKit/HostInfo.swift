import CLibvirt
import Foundation

public struct HostNodeInfo: Sendable, Hashable {
    public let model: String
    public let memoryKiB: UInt64
    public let cpus: UInt
    public let mhz: UInt
    public let sockets: UInt
    public let cores: UInt
    public let threads: UInt
}

public struct HostMemoryStats: Sendable, Hashable {
    public init(totalKiB: UInt64?, freeKiB: UInt64?, availableKiB: UInt64?,
                buffersKiB: UInt64?, cachedKiB: UInt64?) {
        self.totalKiB = totalKiB; self.freeKiB = freeKiB; self.availableKiB = availableKiB
        self.buffersKiB = buffersKiB; self.cachedKiB = cachedKiB
    }

    public let totalKiB: UInt64?
    public let freeKiB: UInt64?
    public let availableKiB: UInt64?
    public let buffersKiB: UInt64?
    public let cachedKiB: UInt64?

    /// Memory applications could still claim. Linux hosts report no
    /// `available` field through libvirt, only `free`, `buffers` and `cached`:
    /// page cache is reclaimable, so counting it as used made a host with a
    /// warm cache look ~full (e.g. "124 of 125 GiB" while 60 GiB were in use).
    public var usableKiB: UInt64? {
        if let availableKiB { return availableKiB }
        guard let freeKiB else { return nil }
        return freeKiB + (buffersKiB ?? 0) + (cachedKiB ?? 0)
    }

    public var usedKiB: UInt64? {
        guard let total = totalKiB, let usable = usableKiB else { return nil }
        return total > usable ? total - usable : 0
    }
}

public struct HostSummary: Sendable, Hashable {
    public let hostname: String?
    public let libvirtVersion: String
    public let node: HostNodeInfo
    public let memory: HostMemoryStats?
    public let domainCount: Int
    public let runningCount: Int
}

extension LibvirtConnection {
    /// Libvirt daemon version reported by the connected host.
    public func libvirtVersion() async throws -> String {
        try await run { conn in
            var version: UInt = 0
            guard virConnectGetLibVersion(conn, &version) == 0 else {
                throw LibvirtError.lastError(fallback: "Failed to read libvirt version")
            }
            let major = version / 1_000_000
            let minor = (version % 1_000_000) / 1_000
            let release = version % 1_000
            return "\(major).\(minor).\(release)"
        }
    }

    public func nodeInfo() async throws -> HostNodeInfo {
        try await run { conn in
            var info = virNodeInfo()
            guard virNodeGetInfo(conn, &info) == 0 else {
                throw LibvirtError.lastError(fallback: "Failed to read host information")
            }
            let model = withUnsafeBytes(of: info.model) { raw in
                let bytes = raw.bindMemory(to: CChar.self)
                return String(cString: bytes.baseAddress!)
            }
            return HostNodeInfo(
                model: model.trimmingCharacters(in: .controlCharacters),
                memoryKiB: UInt64(info.memory),
                cpus: UInt(info.cpus),
                mhz: UInt(info.mhz),
                sockets: UInt(info.sockets),
                cores: UInt(info.cores),
                threads: UInt(info.threads))
        }
    }

    public func nodeMemoryStats() async throws -> HostMemoryStats {
        try await run { conn in
            var nparams: Int32 = 0
            guard virNodeGetMemoryStats(conn, -1, nil, &nparams, 0) == 0, nparams > 0 else {
                throw LibvirtError.lastError(fallback: "Failed to read host memory stats")
            }
            let count = Int(nparams)
            let buffer = UnsafeMutablePointer<virNodeMemoryStats>.allocate(capacity: count)
            defer { buffer.deallocate() }
            buffer.initialize(repeating: virNodeMemoryStats(), count: count)
            var actual = nparams
            guard virNodeGetMemoryStats(conn, -1, buffer, &actual, 0) == 0 else {
                throw LibvirtError.lastError(fallback: "Failed to read host memory stats")
            }
            var fields: [String: UInt64] = [:]
            for i in 0..<Int(actual) {
                let key = withUnsafeBytes(of: buffer[i].field) { raw in
                    String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                }
                fields[key] = buffer[i].value
            }
            return HostMemoryStats(
                totalKiB: fields["total"],
                freeKiB: fields["free"],
                availableKiB: fields["available"],
                buffersKiB: fields["buffers"],
                cachedKiB: fields["cached"])
        }
    }

    public func hostSummary() async throws -> HostSummary {
        async let host = hostname()
        async let version = libvirtVersion()
        async let node = nodeInfo()
        async let memory = try? nodeMemoryStats()
        async let domains = listDomains()
        let all = try await domains
        return HostSummary(
            hostname: await host,
            libvirtVersion: try await version,
            node: try await node,
            memory: await memory,
            domainCount: all.count,
            runningCount: all.filter(\.isActive).count)
    }
}