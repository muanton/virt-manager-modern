import Foundation
import LibvirtKit
import DomainModel
import ConsoleKit

/// Live state for one connection: the open libvirt handle, its domains, and a
/// background poll that keeps stats fresh. Domain list updates are event-driven.
@MainActor
final class ConnectionSession: ObservableObject, Identifiable {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case reconnecting
        case failed(String)
    }

    let config: ConnectionConfig
    nonisolated var id: UUID { config.id }

    @Published private(set) var status: Status = .disconnected
    /// libvirt's raw error text for the last failed connect (the `.failed`
    /// status carries a friendlier explanation).
    @Published private(set) var failureDetail: String?
    @Published private(set) var domains: [DomainSummary] = []
    @Published private(set) var stats: [String: VMStats] = [:]
    @Published private(set) var configDrift: [String: Bool] = [:]
    @Published private(set) var pools: [StoragePoolInfo] = []
    @Published private(set) var portForwards: [PortForward] = []

    struct DeviceIORates: Identifiable, Equatable {
        let id: String
        let label: String
        var readBps: UInt64
        var writeBps: UInt64
    }

    struct VMStats {
        var cpuPercent: Double
        /// Guest-reported usage when the balloon driver provides statistics,
        /// otherwise the QEMU process RSS on the host (see `memIsGuestReported`).
        var memUsedKiB: UInt64
        var memTotalKiB: UInt64
        var memIsGuestReported: Bool = false
        var diskReadBps: UInt64
        var diskWriteBps: UInt64
        var netRxBps: UInt64
        var netTxBps: UInt64
        var blockDevices: [DeviceIORates] = []
        var netDevices: [DeviceIORates] = []
    }

    /// One point in a VM's rolling usage history, captured each poll cycle.
    struct StatSample: Identifiable, Equatable {
        let at: Date
        let cpuPercent: Double
        let memUsedKiB: UInt64
        let memTotalKiB: UInt64
        let diskReadBps: UInt64
        let diskWriteBps: UInt64
        let netRxBps: UInt64
        let netTxBps: UInt64
        var id: Date { at }
    }
    /// Per-VM rolling history of `StatSample`s (oldest first), capped at
    /// `maxHistorySamples` — about 10 minutes at the 5 s poll cadence.
    @Published private(set) var statHistory: [String: [StatSample]] = [:]
    private let maxHistorySamples = 120
    private var lastCPUSamples: [String: (timeNs: UInt64, at: Date)] = [:]
    private var lastBlockSamples: [String: (readBytes: UInt64, writeBytes: UInt64, at: Date)] = [:]
    private var lastNetSamples: [String: (rxBytes: UInt64, txBytes: UInt64, at: Date)] = [:]
    private var lastBlockDeviceSamples: [String: [String: (read: UInt64, write: UInt64, at: Date)]] = [:]
    private var lastNetDeviceSamples: [String: [String: (read: UInt64, write: UInt64, at: Date)]] = [:]
    /// Domains we already asked to report balloon statistics (once per run).
    private var memStatsPollingRequested: Set<String> = []

    @Published private(set) var networks: [VirtNetwork] = []
    @Published private(set) var volumes: [StorageVolume] = []
    @Published private(set) var usbDevices: [NodeDevice] = []
    @Published private(set) var pciDevices: [NodeDevice] = []
    @Published private(set) var domainCaps: DomainCaps = .fallback
    @Published private(set) var hostSummary: HostSummary?
    @Published private(set) var hostMemoryStats: HostMemoryStats?
    private var hostResourcesLoaded = false

    private var conn: LibvirtConnection?
    private var deregisterEvents: (() -> Void)?
    private var deregisterPoolEvents: (() -> Void)?
    private var pollTask: Task<Void, Never>?

    init(config: ConnectionConfig) {
        self.config = config
    }

    var isConnected: Bool { status == .connected }

    func connect() async {
        guard conn == nil, status != .connecting else { return }
        status = .connecting
        failureDetail = nil
        VMMLog.session.info("Connecting to \(self.config.name, privacy: .public)")
        do {
            let c = try await LibvirtConnection.open(uri: config.uri)
            conn = c
            status = .connected
            try await startDomainEvents(on: c)
            try await startStoragePoolEvents(on: c)
            await refreshDomainList()
            await refreshHostSummary()
            startPolling()
            VMMLog.session.info("Connected to \(self.config.name, privacy: .public) (\(self.domains.count) VMs)")
        } catch {
            // A failure after open (event registration) must not leak the handle.
            conn?.close()
            conn = nil
            failureDetail = error.localizedDescription
            status = .failed(Self.explainConnectError(error.localizedDescription, config: config))
            VMMLog.session.error("Connect failed for \(self.config.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Turns libvirt's transport errors into something actionable. Most
    /// first-connect failures on a Mac are SSH trust/auth problems: libvirt
    /// runs `ssh` without a terminal, so it can't ask about an unknown host
    /// key or a key passphrase.
    static func explainConnectError(_ raw: String, config: ConnectionConfig) -> String {
        let lower = raw.lowercased()
        let host = config.effectiveHost ?? "the host"
        if lower.contains("host key verification failed")
            || lower.contains("remote host identification has changed") {
            return "SSH doesn't trust \(host)'s host key yet. Use Open in Terminal to connect "
                + "once and accept it, then Retry."
        }
        if lower.contains("/dev/tty") || lower.contains("askpass") || lower.contains("passphrase") {
            return "SSH wants a password or key passphrase, which it can't ask for here. Add the key "
                + "to ssh-agent (ssh-add --apple-use-keychain ~/.ssh/id_ed25519), then Retry."
        }
        if lower.contains("permission denied") {
            return config.effectiveTransport == "ssh"
                ? "SSH key authentication to \(host) was refused. Check the username and that your "
                  + "key is in ssh-agent or ~/.ssh/config."
                : "The host refused access: \(raw)"
        }
        if lower.contains("could not resolve hostname") || lower.contains("nodename nor servname") {
            return "Can't resolve \(host). Check the hostname."
        }
        if lower.contains("connection refused") {
            return "\(host) refused the connection. Check the port and that the service is running."
        }
        if lower.contains("timed out") || lower.contains("operation timed out") {
            return "Timed out connecting to \(host)."
        }
        if lower.contains("libvirt-sock") || lower.contains("virtqemud-sock") {
            return "Connected to \(host), but libvirt isn't running there (no libvirt socket)."
        }
        return raw
    }

    func disconnect() {
        VMMLog.session.info("Disconnecting \(self.config.name, privacy: .public)")
        pollTask?.cancel()
        pollTask = nil
        deregisterEvents?()
        deregisterEvents = nil
        deregisterPoolEvents?()
        deregisterPoolEvents = nil
        conn?.close()
        stopAllForwards()
        conn = nil
        domains = []
        pools = []
        networks = []
        volumes = []
        usbDevices = []
        pciDevices = []
        domainCaps = .fallback
        hostResourcesLoaded = false
        resetStatsState()
        hostSummary = nil
        hostMemoryStats = nil
        status = .disconnected
    }

    // MARK: - Domain list (events + explicit refresh)

    func refreshDomainList() async {
        guard let conn else { return }
        do {
            domains = try await conn.listDomains()
        } catch {
            if await !conn.isAlive() { beginReconnect() }
        }
    }

    private func handleDomainEvent(_ kind: DomainLifecycleEvent, summary: DomainSummary?) {
        if let name = summary?.name {
            VMMLog.session.debug("Domain event \(String(describing: kind), privacy: .public) on \(name, privacy: .public)")
        }
        switch kind {
        case .undefined:
            if let uuid = summary?.uuid {
                domains.removeAll { $0.uuid == uuid }
                stats.removeValue(forKey: uuid)
                statHistory.removeValue(forKey: uuid)
                configDrift.removeValue(forKey: uuid)
                lastCPUSamples.removeValue(forKey: uuid)
                lastBlockSamples.removeValue(forKey: uuid)
                lastNetSamples.removeValue(forKey: uuid)
                lastBlockDeviceSamples.removeValue(forKey: uuid)
                lastNetDeviceSamples.removeValue(forKey: uuid)
                memStatsPollingRequested.remove(uuid)
            } else {
                Task { await refreshDomainList() }
            }
            pruneStoppedForwards()
            Task { await refreshHostSummary() }
        case .defined:
            if let s = summary { upsertDomain(s) }
            else { Task { await refreshDomainList() } }
            Task { await refreshHostSummary() }
        default:
            if let s = summary { upsertDomain(s) }
            else { Task { await refreshDomainList() } }
            pruneStoppedForwards()
            Task {
                await refreshStats()
                await refreshConfigDrift()
            }
        }
    }

    private func upsertDomain(_ summary: DomainSummary) {
        if let idx = domains.firstIndex(where: { $0.uuid == summary.uuid }) {
            domains[idx] = summary
        } else {
            domains.append(summary)
            domains.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    private func beginReconnect() {
        guard status == .connected, let dead = conn else { return }
        VMMLog.session.notice("Transport lost for \(self.config.name, privacy: .public) — reconnecting")
        deregisterEvents?()
        deregisterEvents = nil
        deregisterPoolEvents?()
        deregisterPoolEvents = nil
        dead.close()
        stopAllForwards()
        conn = nil
        resetStatsState()
        status = .reconnecting
    }

    /// Forgets every per-domain counter (stats, history, rate baselines, drift).
    private func resetStatsState() {
        stats = [:]
        statHistory = [:]
        configDrift = [:]
        lastCPUSamples = [:]
        lastBlockSamples = [:]
        lastNetSamples = [:]
        lastBlockDeviceSamples = [:]
        lastNetDeviceSamples = [:]
        memStatsPollingRequested = []
    }

    private func attemptReconnect() async {
        guard conn == nil, status == .reconnecting else { return }
        do {
            let c = try await LibvirtConnection.open(uri: config.uri)
            conn = c
            status = .connected
            hostResourcesLoaded = false
            try await startDomainEvents(on: c)
            try await startStoragePoolEvents(on: c)
            await refreshDomainList()
            await refreshHostSummary()
            VMMLog.session.info("Reconnected to \(self.config.name, privacy: .public)")
        } catch { /* poll loop retries */ }
    }

    private func startDomainEvents(on conn: LibvirtConnection) async throws {
        deregisterEvents?()
        deregisterEvents = try await conn.registerDomainEvents { [weak self] kind, summary in
            Task { @MainActor [weak self] in
                self?.handleDomainEvent(kind, summary: summary)
            }
        }
    }

    private func startStoragePoolEvents(on conn: LibvirtConnection) async throws {
        deregisterPoolEvents?()
        deregisterPoolEvents = try await conn.registerStoragePoolEvents(
            onLifecycle: { [weak self] _, _ in
                Task { @MainActor [weak self] in await self?.handleStoragePoolChange() }
            },
            onRefresh: { [weak self] _ in
                Task { @MainActor [weak self] in await self?.handleStoragePoolChange() }
            })
    }

    private func handleStoragePoolChange() async {
        guard conn != nil else { return }
        try? await loadStoragePools()
    }

    func refreshHostSummary() async {
        guard let conn else { return }
        if let summary = try? await conn.hostSummary() {
            hostSummary = summary
            hostMemoryStats = summary.memory
        } else {
            hostSummary = nil
        }
        if hostMemoryStats == nil {
            hostMemoryStats = try? await conn.nodeMemoryStats()
        }
    }

    func refreshHostMemoryStats() async {
        guard let conn else { return }
        hostMemoryStats = try? await conn.nodeMemoryStats()
    }

    func hasManagedSave(uuid: String) async throws -> Bool {
        try await requireConnection().hasManagedSave(uuid: uuid)
    }

    func removeManagedSave(uuid: String) async throws {
        try await requireConnection().removeManagedSave(uuid: uuid)
    }

    func networkXML(name: String) async throws -> String {
        try await requireConnection().networkXML(name: name)
    }

    private func refreshStats() async {
        guard let conn, let raw = try? await conn.allDomainStats() else { return }
        let now = Date()
        var next: [String: VMStats] = [:]
        var nextHistory: [String: [StatSample]] = [:]
        for (uuid, s) in raw {
            var cpu: Double = 0
            if let prev = lastCPUSamples[uuid], s.cpuTimeNs >= prev.timeNs {
                let elapsed = now.timeIntervalSince(prev.at)
                let vcpus = max(1, s.vcpuCount)
                if elapsed > 0.2 {
                    cpu = Double(s.cpuTimeNs - prev.timeNs) / (elapsed * 1e9 * Double(vcpus)) * 100
                    cpu = min(100, max(0, cpu))
                } else {
                    cpu = stats[uuid]?.cpuPercent ?? 0
                }
            }
            lastCPUSamples[uuid] = (s.cpuTimeNs, now)

            var readBps: UInt64 = 0, writeBps: UInt64 = 0
            if let prev = lastBlockSamples[uuid],
               s.blockReadBytes >= prev.readBytes, s.blockWriteBytes >= prev.writeBytes {
                let elapsed = now.timeIntervalSince(prev.at)
                if elapsed > 0.2 {
                    readBps = UInt64(Double(s.blockReadBytes - prev.readBytes) / elapsed)
                    writeBps = UInt64(Double(s.blockWriteBytes - prev.writeBytes) / elapsed)
                } else {
                    readBps = stats[uuid]?.diskReadBps ?? 0
                    writeBps = stats[uuid]?.diskWriteBps ?? 0
                }
            }
            lastBlockSamples[uuid] = (s.blockReadBytes, s.blockWriteBytes, now)

            var rxBps: UInt64 = 0, txBps: UInt64 = 0
            if let prev = lastNetSamples[uuid],
               s.netRxBytes >= prev.rxBytes, s.netTxBytes >= prev.txBytes {
                let elapsed = now.timeIntervalSince(prev.at)
                if elapsed > 0.2 {
                    rxBps = UInt64(Double(s.netRxBytes - prev.rxBytes) / elapsed)
                    txBps = UInt64(Double(s.netTxBytes - prev.txBytes) / elapsed)
                } else {
                    rxBps = stats[uuid]?.netRxBps ?? 0
                    txBps = stats[uuid]?.netTxBps ?? 0
                }
            }
            lastNetSamples[uuid] = (s.netRxBytes, s.netTxBytes, now)

            let blockRates = Self.deviceIORates(
                devices: s.blockDevices.map { ("b\($0.index)", $0.name, $0.readBytes, $0.writeBytes) },
                last: lastBlockDeviceSamples[uuid] ?? [:],
                now: now,
                fallback: stats[uuid]?.blockDevices ?? [])
            lastBlockDeviceSamples[uuid] = blockRates.last

            let netRates = Self.deviceIORates(
                devices: s.netDevices.map { ("n\($0.index)", $0.name, $0.rxBytes, $0.txBytes) },
                last: lastNetDeviceSamples[uuid] ?? [:],
                now: now,
                fallback: stats[uuid]?.netDevices ?? [])
            lastNetDeviceSamples[uuid] = netRates.last

            let guestUsed = s.guestUsedKiB
            let memUsed = guestUsed ?? s.balloonRSSKiB
            if guestUsed == nil, s.balloonCurrentKiB > 0 { requestMemoryStatsPolling(uuid: uuid) }

            next[uuid] = VMStats(cpuPercent: cpu,
                                 memUsedKiB: memUsed,
                                 memTotalKiB: s.balloonCurrentKiB,
                                 memIsGuestReported: guestUsed != nil,
                                 diskReadBps: readBps,
                                 diskWriteBps: writeBps,
                                 netRxBps: rxBps,
                                 netTxBps: txBps,
                                 blockDevices: blockRates.rates,
                                 netDevices: netRates.rates)

            var history = statHistory[uuid] ?? []
            history.append(StatSample(at: now, cpuPercent: cpu,
                                      memUsedKiB: memUsed,
                                      memTotalKiB: s.balloonCurrentKiB,
                                      diskReadBps: readBps, diskWriteBps: writeBps,
                                      netRxBps: rxBps, netTxBps: txBps))
            if history.count > maxHistorySamples {
                history.removeFirst(history.count - maxHistorySamples)
            }
            nextHistory[uuid] = history
        }
        stats = next
        statHistory = nextHistory
        lastCPUSamples = lastCPUSamples.filter { next[$0.key] != nil }
        lastBlockSamples = lastBlockSamples.filter { next[$0.key] != nil }
        lastNetSamples = lastNetSamples.filter { next[$0.key] != nil }
        lastBlockDeviceSamples = lastBlockDeviceSamples.filter { next[$0.key] != nil }
        lastNetDeviceSamples = lastNetDeviceSamples.filter { next[$0.key] != nil }
        // A stopped VM loses its live stats period; ask again after it restarts.
        memStatsPollingRequested = memStatsPollingRequested.filter { next[$0] != nil }
        await refreshConfigDrift()
    }

    /// Turns on the guest balloon driver's statistics (live only) so memory use
    /// reflects what the guest sees instead of the host-side RSS, which for a
    /// long-running VM is usually the full allocation. Once per domain per run;
    /// a guest without a virtio balloon simply keeps reporting RSS.
    private func requestMemoryStatsPolling(uuid: String) {
        guard AppPreferences.shared.guestMemoryStatsEnabled,
              !memStatsPollingRequested.contains(uuid), let conn else { return }
        memStatsPollingRequested.insert(uuid)
        Task { try? await conn.enableMemoryStatsPolling(uuid: uuid) }
    }

    private static func deviceIORates(
        devices: [(id: String, label: String, read: UInt64, write: UInt64)],
        last: [String: (read: UInt64, write: UInt64, at: Date)],
        now: Date,
        fallback: [DeviceIORates]
    ) -> (rates: [DeviceIORates], last: [String: (read: UInt64, write: UInt64, at: Date)]) {
        var nextLast = last
        var rates: [DeviceIORates] = []
        for d in devices {
            var readBps: UInt64 = 0, writeBps: UInt64 = 0
            if let prev = last[d.id], d.read >= prev.read, d.write >= prev.write {
                let elapsed = now.timeIntervalSince(prev.at)
                if elapsed > 0.2 {
                    readBps = UInt64(Double(d.read - prev.read) / elapsed)
                    writeBps = UInt64(Double(d.write - prev.write) / elapsed)
                } else {
                    readBps = fallback.first(where: { $0.id == d.id })?.readBps ?? 0
                    writeBps = fallback.first(where: { $0.id == d.id })?.writeBps ?? 0
                }
            }
            nextLast[d.id] = (d.read, d.write, now)
            rates.append(DeviceIORates(id: d.id, label: d.label,
                                       readBps: readBps, writeBps: writeBps))
        }
        return (rates, nextLast)
    }

    // MARK: - Port forwarding

    /// Opens an SSH `-L` tunnel from `localhost` to a guest IP:port (routed
    /// through the libvirt host). No-op for non-SSH connections.
    func addPortForward(uuid: String, guestIP: String, guestPort: Int, label: String) async {
        guard let sshHost = config.sshHost else { return }
        // Keep the tunnel a pure local across the await so it isn't shared with
        // main-actor state mid-suspension (mirrors SpiceConsoleSession.start).
        do {
            let t = try SSHTunnel(sshHost: sshHost, sshUser: config.sshUser,
                                  sshPort: config.sshPort,
                                  remoteHost: guestIP, remotePort: guestPort)
            try t.start()
            try await t.waitUntilReady(timeout: 15)
            portForwards.append(PortForward(vmUUID: uuid, guestIP: guestIP, guestPort: guestPort,
                                            localPort: t.localPort, label: label,
                                            status: .active, tunnel: t))
        } catch {
            portForwards.append(PortForward(vmUUID: uuid, guestIP: guestIP, guestPort: guestPort,
                                            localPort: 0, label: label,
                                            status: .failed(error.localizedDescription), tunnel: nil))
        }
    }

    func removePortForward(id: UUID) {
        guard let idx = portForwards.firstIndex(where: { $0.id == id }) else { return }
        portForwards[idx].tunnel?.stop()
        portForwards.remove(at: idx)
    }

    /// Tears down forwards for VMs that are no longer running.
    private func pruneStoppedForwards() {
        let active = Set(domains.filter { $0.isActive }.map { $0.uuid })
        for f in portForwards where !active.contains(f.vmUUID) { f.tunnel?.stop() }
        portForwards.removeAll { !active.contains($0.vmUUID) }
    }

    /// Stops every forward's `ssh` process. Called on disconnect/reconnect and
    /// on app termination (orphaned children otherwise survive process exit).
    func stopAllForwards() {
        for f in portForwards { f.tunnel?.stop() }
        portForwards = []
    }

    func hasConfigDrift(uuid: String) -> Bool {
        configDrift[uuid] == true
    }

    func clearConfigDrift(uuid: String) {
        configDrift[uuid] = false
    }

    private func refreshConfigDrift() async {
        guard let conn else { return }
        var next: [String: Bool] = [:]
        for domain in domains where domain.isActive {
            if let updated = try? await conn.domainIsUpdated(uuid: domain.uuid) {
                next[domain.uuid] = updated
            }
        }
        configDrift = next
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                guard let self else { break }
                if self.status == .reconnecting {
                    await self.attemptReconnect()
                } else if self.status == .connected {
                    if let conn = self.conn, await !conn.isAlive() {
                        self.beginReconnect()
                    } else {
                        await self.refreshStats()
                        await self.refreshHostMemoryStats()
                    }
                }
            }
        }
    }

    // MARK: - Errors

    private func requireConnection() throws -> LibvirtConnection {
        guard let conn else { throw LibvirtError(message: "Not connected to \(config.name)") }
        return conn
    }

    // MARK: - Queries

    func interfaceAddresses(uuid: String) async throws -> [IfaceAddr] {
        try await requireConnection().interfaceAddresses(uuid: uuid)
    }

    func guestAgentStatus(uuid: String) async throws -> GuestAgentStatus {
        try await requireConnection().guestAgentStatus(uuid: uuid)
    }

    func guestInfo(uuid: String) async throws -> GuestInfo {
        try await requireConnection().guestInfo(uuid: uuid)
    }

    func domainXML(uuid: String) async throws -> String {
        try await requireConnection().domainXML(uuid: uuid)
    }

    func domainLiveXML(uuid: String) async throws -> String {
        try await requireConnection().domainLiveXML(uuid: uuid)
    }

    func domainPersistentXML(uuid: String) async throws -> String {
        try await requireConnection().domainPersistentXML(uuid: uuid)
    }

    /// Saved domain definition for the hardware editor. While a VM is running,
    /// `domainXML` returns the live config (which may lack staged CD-ROM media);
    /// this returns the persistent definition that `defineXML` writes.
    func editingDomainXML(uuid: String) async throws -> String {
        if domain(uuid: uuid)?.isActive == true {
            return try await domainPersistentXML(uuid: uuid)
        }
        return try await domainXML(uuid: uuid)
    }

    /// Inserts or replaces CD-ROM media on a running guest (live + saved).
    func syncCdromMedia(uuid: String, config: DomainConfig) async throws {
        guard domain(uuid: uuid)?.isActive == true else { return }
        let conn = try requireConnection()
        for device in config.deviceList() where device.kind == .cdrom {
            guard let xml = config.cdromUpdateXML(deviceID: device.id) else { continue }
            try await conn.updateDevice(uuid: uuid, deviceXML: xml, live: true, persistent: true)
        }
    }

    func domainIsUpdated(uuid: String) async throws -> Bool {
        try await requireConnection().domainIsUpdated(uuid: uuid)
    }

    /// Reverts hot-pluggable live changes toward the saved configuration.
    func revertLiveToSaved(uuid: String) async throws {
        let conn = try requireConnection()
        let liveXML = try await conn.domainLiveXML(uuid: uuid)
        let savedXML = try await conn.domainPersistentXML(uuid: uuid)
        let live = try DomainConfig(xml: liveXML)
        let saved = try DomainConfig(xml: savedXML)

        // Online vCPUs (the boot count) are what can change live; comparing the
        // maximum made revert fail whenever a saved edit had raised it.
        if live.vcpuCurrent != saved.vcpuCurrent, saved.vcpuCurrent <= live.vcpu {
            try await conn.setLiveVcpus(uuid: uuid, count: saved.vcpuCurrent)
        }
        if live.currentMemoryKiB != saved.currentMemoryKiB {
            try await conn.setLiveMemory(uuid: uuid, kib: saved.currentMemoryKiB)
        }

        let liveMap = live.deviceXMLBySignature()
        let savedMap = saved.deviceXMLBySignature()
        let liveOnly = Set(liveMap.keys).subtracting(savedMap.keys)
        let savedOnly = Set(savedMap.keys).subtracting(liveMap.keys)

        // A CD-ROM whose only difference is its media (inserted/ejected) gets
        // the saved media swapped in place: libvirt refuses to hot-unplug a
        // CD-ROM, so detach + attach always failed (e.g. after an eject).
        var liveCDROMs: [String: String] = [:]
        for sig in liveOnly { if let t = Self.cdromTarget(sig) { liveCDROMs[t] = sig } }
        var handled = Set<String>()
        for sig in savedOnly.sorted() {
            guard let target = Self.cdromTarget(sig), let liveSig = liveCDROMs[target],
                  let xml = savedMap[sig] else { continue }
            try await conn.updateDevice(uuid: uuid, deviceXML: xml, live: true, persistent: false)
            handled.formUnion([sig, liveSig])
        }

        for sig in liveOnly.subtracting(handled).sorted() {
            guard let xml = liveMap[sig] else { continue }
            try await conn.detachDevice(uuid: uuid, deviceXML: xml, live: true, persistent: false)
        }
        for sig in savedOnly.subtracting(handled).sorted() {
            guard let xml = savedMap[sig] else { continue }
            try await conn.attachDevice(uuid: uuid, deviceXML: xml, live: true, persistent: false)
        }
        await refreshConfigDrift()
    }

    /// Makes the running configuration the saved one.
    func saveLiveAsPersistent(uuid: String) async throws {
        let xml = try await requireConnection().domainLiveXMLForDefine(uuid: uuid)
        try await defineXML(xml)
    }

    /// "bus/target" of a CD-ROM device-diff signature
    /// (`Disk (cdrom, sata/sda): /path.iso`), nil for anything else.
    private static func cdromTarget(_ signature: String) -> String? {
        let prefix = "Disk (cdrom, "
        guard signature.hasPrefix(prefix),
              let close = signature.firstIndex(of: ")") else { return nil }
        return String(signature[signature.index(signature.startIndex,
                                                offsetBy: prefix.count)..<close])
    }

    func sendKey(uuid: String, combo: GuestKeyCombo) async throws {
        try await requireConnection().sendKey(uuid: uuid, combo: combo)
    }

    func snapshots(uuid: String) async throws -> [Snapshot] {
        try await requireConnection().listSnapshots(uuid: uuid)
    }

    func domain(uuid: String) -> DomainSummary? {
        domains.first { $0.uuid == uuid }
    }

    func autostart(uuid: String) async throws -> Bool {
        try await requireConnection().autostart(uuid: uuid)
    }

    // MARK: - Mutations

    @discardableResult
    func defineXML(_ xml: String) async throws -> DomainSummary {
        let summary = try await requireConnection().defineXML(xml)
        await refreshDomainList()
        return summary
    }

    func defineAndReturnUUID(_ xml: String) async throws -> String {
        try await defineXML(xml).uuid
    }

    func createDomain(xml: String) async throws -> String {
        try await defineAndReturnUUID(xml)
    }

    func cloneVolume(path: String, newName: String) async throws -> String {
        let p = try await requireConnection().cloneVolume(path: path, newName: newName)
        hostResourcesLoaded = false
        return p
    }

    func uploadISO(pool: String, name: String, localURL: URL,
                   progress: @escaping @MainActor (Double) -> Void) async throws -> String {
        let path = try await requireConnection().uploadVolume(pool: pool, name: name, localURL: localURL) { p in
            Task { @MainActor in progress(p) }
        }
        await loadHostResources(force: true)
        return path
    }

    func downloadVolume(path: String, localURL: URL,
                        progress: @escaping @MainActor (Double) -> Void) async throws {
        try await requireConnection().downloadVolume(path: path, localURL: localURL) { p in
            Task { @MainActor in progress(p) }
        }
    }

    func openSerialConsole(uuid: String,
                           onData: @escaping @Sendable (Data) -> Void,
                           onClose: @escaping @Sendable (String?) -> Void) async throws -> SerialConsoleHandle {
        try await requireConnection().openSerialConsole(uuid: uuid, onData: onData, onClose: onClose)
    }

    func attachDevice(uuid: String, xml: String, live: Bool, persistent: Bool) async throws {
        try await requireConnection().attachDevice(uuid: uuid, deviceXML: xml, live: live, persistent: persistent)
    }

    func detachDevice(uuid: String, xml: String, live: Bool, persistent: Bool) async throws {
        try await requireConnection().detachDevice(uuid: uuid, deviceXML: xml, live: live, persistent: persistent)
    }

    func setVcpusLive(uuid: String, count: Int) async throws {
        try await requireConnection().setVcpusLive(uuid: uuid, count: count)
        await refreshDomainList()
    }

    func setMemoryLive(uuid: String, kib: UInt64) async throws {
        try await requireConnection().setMemoryLive(uuid: uuid, kib: kib)
        await refreshDomainList()
    }

    func createSnapshot(uuid: String, name: String, description: String) async throws {
        try await requireConnection().createSnapshot(uuid: uuid, name: name, description: description)
    }

    func revertToSnapshot(uuid: String, name: String) async throws {
        try await requireConnection().revertToSnapshot(uuid: uuid, name: name)
        await refreshDomainList()
    }

    func deleteSnapshot(uuid: String, name: String) async throws {
        try await requireConnection().deleteSnapshot(uuid: uuid, name: name)
    }

    func perform(_ action: DomainAction, on uuid: String) async throws {
        let conn = try requireConnection()
        if let name = domain(uuid: uuid)?.name {
            VMMLog.session.info("\(String(describing: action), privacy: .public) on \(name, privacy: .public)")
        }
        switch action {
        case .shutdown, .reboot, .forceOff: await ejectCdromMediaLive(uuid: uuid)
        default: break
        }
        try await conn.perform(action, uuid: uuid)
        await refreshDomainList()
        await refreshStats()
    }

    /// Deletes a VM and optionally its storage. Throws on failure; returns a
    /// warning string when the VM was removed but some disks could not be deleted.
    func deleteVM(uuid: String, deleteStoragePaths: [String]) async throws -> String? {
        let conn = try requireConnection()
        if domain(uuid: uuid)?.isActive == true {
            try await conn.perform(.forceOff, uuid: uuid)
        }
        try await conn.perform(.undefine, uuid: uuid)

        var failures: [String] = []
        for path in deleteStoragePaths {
            do { try await conn.deleteVolume(path: path) }
            catch { failures.append("\(path): \(error.localizedDescription)") }
        }
        await refreshDomainList()
        hostResourcesLoaded = false
        guard failures.isEmpty else {
            return "The VM was deleted, but some storage could not be removed:\n"
                + failures.joined(separator: "\n")
        }
        return nil
    }

    /// Ejects installer media from the running guest only — saved config keeps
    /// the ISO path so the next start still has the disc the user configured.
    func ejectCdromMediaLive(uuid: String) async {
        guard domain(uuid: uuid)?.isActive == true,
              let conn,
              let xml = try? await conn.domainXML(uuid: uuid),
              let cfg = try? DomainConfig(xml: xml) else { return }
        for deviceXML in cfg.cdromEjectXMLs() {
            try? await conn.updateDevice(uuid: uuid, deviceXML: deviceXML,
                                         live: true, persistent: false)
        }
    }

    func ejectCDROM(uuid: String, deviceID: String) async throws {
        let conn = try requireConnection()
        let xml = try await conn.domainXML(uuid: uuid)
        let cfg = try DomainConfig(xml: xml)
        guard let deviceXML = cfg.cdromEjectXML(deviceID: deviceID) else {
            throw LibvirtError(message: "CD-ROM device not found")
        }
        try await conn.updateDevice(uuid: uuid, deviceXML: deviceXML,
                                    live: domain(uuid: uuid)?.isActive ?? false,
                                    persistent: true)
    }

    func setAutostart(uuid: String, _ on: Bool) async throws {
        try await requireConnection().setAutostart(uuid: uuid, on)
    }

    func createVolume(pool: String, name: String, capacityBytes: UInt64,
                      format: String) async throws -> StorageVolume {
        let vol = try await requireConnection().createVolume(pool: pool, name: name,
                                                             capacityBytes: capacityBytes, format: format)
        volumes.append(vol)
        try await loadStoragePools()
        return vol
    }

    // MARK: - Host resources

    func loadHostResources(force: Bool = false) async {
        guard let conn, force || !hostResourcesLoaded else { return }
        hostResourcesLoaded = true
        async let n = try? conn.listNetworks()
        async let v = try? conn.listVolumes()
        async let u = try? conn.listNodeDevices(kind: .usb)
        async let p = try? conn.listNodeDevices(kind: .pci)
        async let c = try? conn.domainCapabilities()
        async let pl = try? conn.listStoragePools()
        networks = await n ?? []
        volumes = await v ?? []
        usbDevices = await u ?? []
        pciDevices = await p ?? []
        domainCaps = await c ?? .fallback
        pools = await pl ?? []
    }

    func loadStoragePools() async throws {
        pools = try await requireConnection().listStoragePools()
        volumes = try await requireConnection().listVolumes()
        hostResourcesLoaded = true
    }

    func setPoolActive(name: String, active: Bool) async throws {
        try await requireConnection().setStoragePoolActive(name: name, active: active)
        try await loadStoragePools()
    }

    func refreshPool(name: String) async throws {
        try await requireConnection().refreshStoragePool(name: name)
        try await loadStoragePools()
    }

    func deleteVolume(path: String) async throws {
        try await requireConnection().deleteVolume(path: path)
        volumes.removeAll { $0.path == path }
    }

    func resizeVolume(path: String, capacityBytes: UInt64) async throws {
        try await requireConnection().resizeVolume(path: path, capacityBytes: capacityBytes)
        try await loadStoragePools()
    }

    func wipeVolume(path: String) async throws {
        try await requireConnection().wipeVolume(path: path)
    }

    func screenshot(uuid: String) async throws -> DomainScreenshot {
        try await requireConnection().screenshot(uuid: uuid)
    }

    func loadNetworks() async throws {
        networks = try await requireConnection().listNetworks()
        hostResourcesLoaded = true
    }

    @discardableResult
    func defineNetwork(xml: String) async throws -> VirtNetwork {
        let net = try await requireConnection().defineNetwork(xml: xml)
        try await loadNetworks()
        return net
    }

    func setNetworkActive(name: String, active: Bool) async throws {
        try await requireConnection().setNetworkActive(name: name, active: active)
        try await loadNetworks()
    }

    func undefineNetwork(name: String) async throws {
        try await requireConnection().undefineNetwork(name: name)
        try await loadNetworks()
    }

    var storagePools: [String] {
        let names = Set(volumes.map(\.pool))
        if !names.isEmpty { return names.sorted() }
        if !pools.isEmpty { return pools.map(\.name).sorted() }
        return ["default"]
    }
}