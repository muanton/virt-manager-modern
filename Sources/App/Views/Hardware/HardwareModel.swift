import Foundation
import DomainModel
import LibvirtKit

/// Working-copy editing model for a VM's hardware. Holds an in-memory
/// `DomainConfig`; all edits mutate it and mark the model dirty. `apply()`
/// persists via `defineXML` (takes effect after the VM restarts).
@MainActor
final class HardwareModel: ObservableObject {
    @Published private(set) var devices: [Device] = []
    @Published var dirty = false
    @Published var loadError: String?
    @Published var applying = false
    @Published var applyMessage: String?
    @Published private(set) var liveDiffersFromSaved = false
    @Published private(set) var configChanges: [DomainConfigChange] = []
    @Published private(set) var liveXML: String?
    @Published private(set) var persistentXML: String?

    private(set) var config: DomainConfig?
    let session: ConnectionSession
    let uuid: String

    init(session: ConnectionSession, uuid: String) {
        self.session = session
        self.uuid = uuid
    }

    var networks: [VirtNetwork] { session.networks }
    var volumes: [StorageVolume] { session.volumes }
    var usbDevices: [NodeDevice] { session.usbDevices }
    var pciDevices: [NodeDevice] { session.pciDevices }
    var storagePools: [String] { session.storagePools }
    func loadHostResources() async { await session.loadHostResources() }

    func createVolume(pool: String, name: String, sizeGiB: Double, format: String) async -> StorageVolume? {
        let bytes = UInt64(max(0, sizeGiB) * 1024 * 1024 * 1024)
        do { return try await session.createVolume(pool: pool, name: name, capacityBytes: bytes, format: format) }
        catch { applyMessage = error.localizedDescription; return nil }
    }

    func fieldString(_ id: String, _ loc: FieldLocator) -> String { config?.fieldString(deviceID: id, loc) ?? "" }
    func fieldBool(_ id: String, _ loc: FieldLocator) -> Bool { config?.fieldBool(deviceID: id, loc) ?? false }
    func setField(_ id: String, _ loc: FieldLocator, string: String?) {
        config?.setField(deviceID: id, loc, string: string); touched()
    }
    func setField(_ id: String, _ loc: FieldLocator, bool: Bool) {
        config?.setField(deviceID: id, loc, bool: bool); touched()
    }
    func setInterfaceSource(_ id: String, type: String, source: String) {
        config?.setInterfaceSource(deviceID: id, type: type, source: source); touched()
    }
    /// `format` is the picked storage volume's format, so `<driver type>` matches it.
    func setDiskSource(_ id: String, path: String, format: String? = nil) {
        config?.setDiskSource(deviceID: id, path: path, format: format); touched()
    }

    var isLoaded: Bool { config != nil }

    func load() async {
        applyMessage = nil
        do {
            let xml = try await session.editingDomainXML(uuid: uuid)
            config = try DomainConfig(xml: xml)
            loadedFirmwareIsEFI = config?.firmwareIsEFI
            devices = config?.deviceList() ?? []
            dirty = false
            loadError = nil
            await refreshConfigSyncState()
        } catch {
            loadError = error.localizedDescription
        }
    }

    func refreshConfigSyncState() async {
        guard isRunning else {
            liveDiffersFromSaved = false
            configChanges = []
            liveXML = nil
            persistentXML = nil
            return
        }
        if session.hasConfigDrift(uuid: uuid) {
            await loadConfigDiffDetails()
            return
        }
        liveDiffersFromSaved = false
        configChanges = []
        liveXML = nil
        persistentXML = nil
    }

    private func loadConfigDiffDetails() async {
        do {
            let updated = try await session.domainIsUpdated(uuid: uuid)
            liveDiffersFromSaved = updated
            guard updated else {
                configChanges = []
                liveXML = nil
                persistentXML = nil
                return
            }
            let live = try await session.domainLiveXML(uuid: uuid)
            let saved = try await session.domainPersistentXML(uuid: uuid)
            liveXML = live
            persistentXML = saved
            configChanges = try DomainConfigDiff.changes(liveXML: live, savedXML: saved)
        } catch {
            liveDiffersFromSaved = session.hasConfigDrift(uuid: uuid)
            configChanges = []
            liveXML = nil
            persistentXML = nil
        }
    }

    /// Drops unsaved live hotplug changes and restores the running guest toward saved XML.
    func revertLiveToSaved() async {
        applying = true
        defer { applying = false }
        do {
            try await session.revertLiveToSaved(uuid: uuid)
            applyMessage = "Running configuration reverted toward saved."
            await refreshConfigSyncState()
            await load()
        } catch {
            applyMessage = error.localizedDescription
        }
    }

    /// Writes the running configuration to the saved definition (survives reboot).
    func syncSavedFromLive() async {
        guard liveXML != nil else { return }
        applying = true
        defer { applying = false }
        do {
            try await session.saveLiveAsPersistent(uuid: uuid)
            session.clearConfigDrift(uuid: uuid)
            applyMessage = "Saved configuration updated from the running VM."
            await refreshConfigSyncState()
            await load()
        } catch {
            applyMessage = error.localizedDescription
        }
    }

    func revert() { Task { await load() } }

    func apply() async {
        guard let config else { return }
        applying = true
        defer { applying = false }
        do {
            _ = try await session.defineXML(config.xmlString())
            if isRunning {
                try await session.syncCdromMedia(uuid: uuid, config: config)
                applyMessage = "Applied. CD-ROM media is live; other changes need a VM restart."
            } else {
                applyMessage = "Applied. Changes take effect when the VM starts."
            }
            await load()
        } catch {
            applyMessage = error.localizedDescription
        }
    }

    var isRunning: Bool { session.domain(uuid: uuid)?.isActive == true }

    /// Whether libvirt/QEMU can hot-(un)plug this device on a running guest.
    /// CD-ROMs never can (media changes go through update-device instead), and
    /// disks only on buses with hotplug: virtio, SCSI, USB — not SATA/IDE.
    static func isHotpluggable(kind: DeviceKind, diskBus: String?) -> Bool {
        switch kind {
        case .disk: return ["virtio", "scsi", "usb"].contains(diskBus ?? "")
        case .interface, .hostdev: return true
        default: return false
        }
    }

    func isHotpluggable(_ device: Device) -> Bool {
        Self.isHotpluggable(kind: device.kind, diskBus: disk(id: device.id)?.bus)
    }

    func attachDeviceLive(xml: String) async -> Bool {
        applying = true
        defer { applying = false }
        do {
            try await session.attachDevice(uuid: uuid, xml: xml, live: true, persistent: true)
            await load()
            applyMessage = "Device attached to the running VM."
            return true
        } catch {
            applyMessage = error.localizedDescription
            return false
        }
    }

    func detachDeviceLive(id: String) async -> Bool {
        guard let xml = config?.deviceXML(id: id) else { return false }
        applying = true
        defer { applying = false }
        do {
            try await session.detachDevice(uuid: uuid, xml: xml, live: true, persistent: true)
            await load()
            applyMessage = "Device detached from the running VM."
            return true
        } catch {
            applyMessage = error.localizedDescription
            return false
        }
    }

    func applyVcpusLive(_ count: Int) async {
        applying = true
        defer { applying = false }
        do {
            try await session.setVcpusLive(uuid: uuid, count: count)
            // Reloading would discard other staged edits; the working copy
            // already holds this count.
            if !dirty { await load() }
            applyMessage = "vCPU count changed on the running VM."
        } catch {
            applyMessage = error.localizedDescription
        }
    }

    func applyMemoryLive(currentMiB: Double) async {
        applying = true
        defer { applying = false }
        do {
            try await session.setMemoryLive(uuid: uuid, kib: UInt64(max(0, currentMiB) * 1024))
            if !dirty { await load() }
            applyMessage = "Memory changed on the running VM."
        } catch {
            applyMessage = error.localizedDescription
        }
    }

    func addBlockReason(for kind: DeviceKind) -> String? { config?.addBlockReason(for: kind) }
    var graphicsTypes: Set<String> { config?.graphicsTypes ?? [] }
    var channelTargetNames: Set<String> { config?.channelTargetNames ?? [] }
    var inputPairs: Set<String> { config?.inputPairs ?? [] }

    func ejectCDROM(_ id: String) async {
        applying = true
        defer { applying = false }
        do {
            // `id` is positional in the saved definition; the running one can
            // order disks differently, so resolve the drive by its target.
            var liveID = id
            if isRunning, let target = config?.disk(id: id)?.target {
                let liveXML = try await session.domainXML(uuid: uuid)
                liveID = try DomainConfig(xml: liveXML).diskDeviceID(forTarget: target) ?? id
            }
            try await session.ejectCDROM(uuid: uuid, deviceID: liveID)
            config?.clearDiskSource(deviceID: id)
            devices = config?.deviceList() ?? []
            applyMessage = "Media ejected."
        } catch {
            applyMessage = error.localizedDescription
        }
    }

    private func touched() {
        devices = config?.deviceList() ?? []
        dirty = true
        applyMessage = nil
    }

    func setCPU(_ count: Int) {
        guard count != config?.vcpu || count != config?.vcpuCurrent else { return }
        config?.vcpu = count; touched()
    }

    func setMemory(currentMiB: Double, maxMiB: Double) {
        config?.currentMemoryKiB = UInt64(max(0, currentMiB)) * 1024
        config?.memoryKiB = UInt64(max(0, maxMiB)) * 1024
        touched()
    }

    func setBootOrder(_ order: [String]) { config?.bootDevices = order; touched() }

    func addDevice(xml: String) {
        do { try config?.appendDeviceXML(xml); touched() }
        catch { applyMessage = error.localizedDescription }
    }

    func removeDevice(id: String) { config?.removeDevice(id: id); touched() }

    func setDeviceXML(id: String, _ xml: String) {
        do { try config?.setDeviceXML(id: id, xml); touched() }
        catch { applyMessage = error.localizedDescription }
    }

    func switchVideoToVirtio() {
        if let xml = config?.xmlSwitchingVideoToVirtio() {
            do { config = try DomainConfig(xml: xml); touched() }
            catch { applyMessage = error.localizedDescription }
        }
    }

    func disk(id: String) -> DiskInfo? { config?.disk(id: id) }
    func nic(id: String) -> NICInfo? { config?.nic(id: id) }
    func deviceXML(id: String) -> String? { config?.deviceXML(id: id) }
    func nextTargetDev(bus: String) -> String { config?.nextTargetDev(bus: bus) ?? "vdb" }

    /// vCPUs the guest boots with (libvirt's `current`, else the maximum).
    var vcpu: Int { config?.vcpuCurrent ?? 1 }
    var currentMemoryMiB: Double { Double(config?.currentMemoryKiB ?? 0) / 1024 }
    var maxMemoryMiB: Double { Double(config?.memoryKiB ?? 0) / 1024 }
    var bootDevices: [String] { config?.bootDevices ?? [] }
    var videoModel: String? { config?.videoModel }

    var vmName: String { config?.name ?? "" }
    var title: String { config?.title ?? "" }
    func setTitle(_ s: String) { config?.title = s; touched() }
    var desc: String { config?.desc ?? "" }
    func setDescription(_ s: String) { config?.desc = s; touched() }
    var domainType: String { config?.domainType ?? "" }
    var arch: String { config?.arch ?? "" }
    var machine: String { config?.machine ?? "" }
    var chipsetIsQ35: Bool { config?.chipsetIsQ35 ?? true }
    func setChipset(q35: Bool) { config?.setChipset(q35: q35); touched() }
    var firmwareIsEFI: Bool { config?.firmwareIsEFI ?? false }
    func setFirmware(efi: Bool) { config?.setFirmware(efi: efi); touched() }
    /// Firmware is always editable, but switching it on a VM that already has an OS
    /// disk will almost certainly stop the guest booting — surface that as a warning.
    /// Only once the user actually picks different firmware — the warning used
    /// to sit permanently under every installed VM.
    var firmwareChangeRisky: Bool {
        guard let config, let loaded = loadedFirmwareIsEFI else { return false }
        return config.firmwareIsEFI != loaded && config.hasInstalledDisk
    }
    private var loadedFirmwareIsEFI: Bool?
    var emulator: String { config?.emulator ?? "" }
    var firmwareLabel: String { config?.firmwareLabel ?? "" }

    func loadAutostart() async -> Bool { (try? await session.autostart(uuid: uuid)) ?? false }
    func setAutostart(_ on: Bool) async -> Bool {
        (try? await session.setAutostart(uuid: uuid, on)) != nil
    }

    var cpuMode: String { config?.cpuMode ?? "" }
    func setCPUMode(_ m: String) {
        guard m != config?.cpuMode else { return }
        config?.cpuMode = m; touched()
    }
    var cpuModelName: String { config?.cpuModelName ?? "" }
    func setCPUModel(_ m: String) { config?.cpuModelName = m; touched() }
    var cpuTopology: (sockets: Int, cores: Int, threads: Int)? { config?.cpuTopology }
    /// libvirt requires sockets × cores × threads == the vCPU count, so an
    /// explicit topology also sets the count.
    func setCPUTopology(_ t: (sockets: Int, cores: Int, threads: Int)?) {
        let cur = config?.cpuTopology
        if let t, let cur, cur == t, t.sockets * t.cores * t.threads == config?.vcpu { return }
        if t == nil, cur == nil { return }
        config?.cpuTopology = t
        if let t { config?.vcpu = t.sockets * t.cores * t.threads }
        touched()
    }

    var bootMenu: Bool { config?.bootMenu ?? false }
    func setBootMenu(_ b: Bool) { config?.bootMenu = b; touched() }
}