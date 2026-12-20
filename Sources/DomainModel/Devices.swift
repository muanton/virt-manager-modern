import Foundation

/// A category of libvirt `<devices>` child, used for the hardware list's icon,
/// label, and which editor to show.
public enum DeviceKind: Equatable, Sendable {
    case disk, cdrom, interface, graphics, video, controller, sound, input
    case channel, serial, console, hostdev, tpm, rng, memballoon
    case watchdog, filesystem, smartcard
    case other(String)   // the raw element name

    public var label: String {
        switch self {
        case .disk: return "Disk"
        case .cdrom: return "CD-ROM"
        case .interface: return "Network"
        case .graphics: return "Display"
        case .video: return "Video"
        case .controller: return "Controller"
        case .sound: return "Sound"
        case .input: return "Input"
        case .channel: return "Channel"
        case .serial: return "Serial"
        case .console: return "Console"
        case .hostdev: return "Host Device"
        case .tpm: return "TPM"
        case .rng: return "RNG"
        case .memballoon: return "Memory Balloon"
        case .watchdog: return "Watchdog"
        case .filesystem: return "Filesystem"
        case .smartcard: return "Smartcard"
        case .other("redirdev"): return "USB Redirector"
        case .other("audio"): return "Audio Backend"
        case .other("panic"): return "Panic Notifier"
        case .other("iommu"): return "IOMMU"
        case .other("vsock"): return "VSOCK"
        case .other("shmem"): return "Shared Memory"
        case .other("hub"): return "USB Hub"
        case .other("parallel"): return "Parallel Port"
        case .other("lease"): return "Lease"
        case .other(let n): return n.capitalized
        }
    }

    public var symbol: String {
        switch self {
        case .disk: return "internaldrive"
        case .cdrom: return "opticaldiscdrive"
        case .interface: return "network"
        case .graphics: return "display"
        case .video: return "rectangle.on.rectangle"
        case .controller: return "cable.connector"
        case .sound: return "speaker.wave.2"
        case .input: return "keyboard"
        case .channel: return "antenna.radiowaves.left.and.right"
        case .serial, .console: return "terminal"
        case .hostdev: return "cpu"
        case .tpm: return "lock.shield"
        case .rng: return "dice"
        case .memballoon: return "memorychip"
        case .watchdog: return "timer"
        case .filesystem: return "folder"
        case .smartcard: return "creditcard"
        case .other("redirdev"), .other("hub"): return "cable.connector.horizontal"
        case .other("audio"): return "waveform"
        case .other: return "puzzlepiece"
        }
    }

    /// The libvirt `<devices>` element name this kind serializes to.
    var elementName: String {
        switch self {
        case .disk, .cdrom: return "disk"
        case .interface: return "interface"
        case .graphics: return "graphics"
        case .video: return "video"
        case .controller: return "controller"
        case .sound: return "sound"
        case .input: return "input"
        case .channel: return "channel"
        case .serial: return "serial"
        case .console: return "console"
        case .hostdev: return "hostdev"
        case .tpm: return "tpm"
        case .rng: return "rng"
        case .memballoon: return "memballoon"
        case .watchdog: return "watchdog"
        case .filesystem: return "filesystem"
        case .smartcard: return "smartcard"
        case .other(let n): return n
        }
    }
}

/// Whether (and how safely) a device can be removed from the VM.
public enum Removability: Equatable, Sendable {
    case ok
    /// Allowed, but the confirmation should spell out the consequence.
    case warning(String)
    /// Not allowed — removal would break the machine; reason shown in the UI.
    case blocked(String)

    public var isBlocked: Bool { if case .blocked = self { return true }; return false }
    public var reason: String? {
        switch self {
        case .ok: return nil
        case .warning(let r), .blocked(let r): return r
        }
    }
}

/// A row in the hardware list. `id` is positional within one loaded document
/// (`"<elementName>-<indexAmongSameName>"`, e.g. `disk-0`, `interface-1`).
public struct Device: Identifiable, Sendable {
    public let id: String
    public let kind: DeviceKind
    public let title: String
    public let subtitle: String
    public let removability: Removability

    public var removable: Bool { !removability.isBlocked }
}

/// Builds well-formed `<device>` XML fragments for Add Hardware and the typed
/// editors. Pure functions — also covered by unit tests.
public enum DeviceBuilder {
    /// Disk on a file or, for `/dev/…` paths (LVM / disk-pool volumes), a
    /// host block device.
    public static func disk(path: String, format: String, bus: String,
                            target: String, readOnly: Bool) -> String {
        let block = DomainConfig.isBlockPath(path)
        var s = "<disk type='\(block ? "block" : "file")' device='disk'>\n"
        s += "  <driver name='qemu' type='\(esc(format))'/>\n"
        s += "  <source \(block ? "dev" : "file")='\(esc(path))'/>\n"
        s += "  <target dev='\(esc(target))' bus='\(esc(bus))'/>\n"
        if readOnly { s += "  <readonly/>\n" }
        s += "</disk>"
        return s
    }

    public static func cdrom(path: String, bus: String, target: String) -> String {
        var s = "<disk type='file' device='cdrom'>\n"
        s += "  <driver name='qemu' type='raw'/>\n"
        if !path.isEmpty { s += "  <source file='\(esc(path))'/>\n" }
        s += "  <target dev='\(esc(target))' bus='\(esc(bus))'/>\n"
        s += "  <readonly/>\n"
        s += "</disk>"
        return s
    }

    public static func interface(sourceKind: String, source: String,
                                 model: String, mac: String?) -> String {
        var s = "<interface type='\(esc(sourceKind))'>\n"
        let attr = sourceKind == "bridge" ? "bridge" : "network"
        s += "  <source \(attr)='\(esc(source))'/>\n"
        s += "  <model type='\(esc(model))'/>\n"
        if let mac, !mac.isEmpty { s += "  <mac address='\(esc(mac))'/>\n" }
        s += "</interface>"
        return s
    }

    /// QEMU `<driver type>` for a storage volume: its own format when that is
    /// a disk-image format, raw for host block devices, else nil (unknown —
    /// caller keeps its default).
    public static func imageFormat(volumeFormat: String?, path: String) -> String? {
        let known: Set<String> = ["raw", "qcow2", "qed", "vmdk", "vpc", "vdi", "vhdx"]
        if let f = volumeFormat?.lowercased(), known.contains(f) { return f }
        if DomainConfig.isBlockPath(path) { return "raw" }
        let ext = (path as NSString).pathExtension.lowercased()
        return known.contains(ext) ? ext : nil
    }

    /// virtiofs share of a host directory (the domain also needs shared
    /// memory — `DomainConfig.appendDeviceXML` adds it).
    public static func filesystem(source: String, target: String) -> String {
        "<filesystem type='mount' accessmode='passthrough'>\n  <driver type='virtiofs'/>\n"
            + "  <source dir='\(esc(source))'/>\n  <target dir='\(esc(target))'/>\n</filesystem>"
    }

    /// SPICE agent channel (clipboard, resolution, etc.).
    public static func spiceChannel() -> String {
        "<channel type='spicevmc'>\n  <target type='virtio' name='com.redhat.spice.0'/>\n</channel>"
    }

    /// QEMU guest agent channel.
    public static func guestAgentChannel() -> String {
        "<channel type='unix'>\n  <target type='virtio' name='org.qemu.guest_agent.0'/>\n</channel>"
    }

    public static func disk(from d: DiskInfo) -> String {
        if d.device == "cdrom" {
            return cdrom(path: d.source ?? "", bus: d.bus ?? "sata", target: d.target)
        }
        return disk(path: d.source ?? "", format: d.driverType ?? "qcow2",
                    bus: d.bus ?? "virtio", target: d.target, readOnly: false)
    }

    public static func interface(from n: NICInfo) -> String {
        interface(sourceKind: n.type == "bridge" ? "bridge" : "network",
                  source: n.source ?? "default", model: n.model ?? "virtio", mac: n.mac)
    }

    /// A minimal valid element for adding a new device of `kind`. Returns nil for
    /// kinds the Add flow builds specially (disk/cdrom need a target; hostdev needs
    /// a host device).
    public static func defaultXML(for kind: DeviceKind) -> String? {
        switch kind {
        case .interface:  return interface(sourceKind: "network", source: "default", model: "virtio", mac: nil)
        case .graphics:   return "<graphics type='vnc' port='-1' autoport='yes' listen='127.0.0.1'/>"
        case .video:      return "<video><model type='virtio' heads='1'/></video>"
        case .sound:      return "<sound model='ich9'/>"
        case .input:      return "<input type='tablet' bus='usb'/>"
        case .controller: return "<controller type='usb' model='qemu-xhci'/>"
        case .channel:    return spiceChannel()
        case .serial:     return "<serial type='pty'/>"
        case .console:    return "<console type='pty'/>"
        case .watchdog:   return "<watchdog model='i6300esb' action='reset'/>"
        case .rng:        return "<rng model='virtio'>\n  <backend model='random'>/dev/urandom</backend>\n</rng>"
        case .tpm:        return "<tpm model='tpm-tis'>\n  <backend type='emulator' version='2.0'/>\n</tpm>"
        case .memballoon: return "<memballoon model='virtio'>\n  <stats period='5'/>\n</memballoon>"
        case .smartcard:  return "<smartcard mode='passthrough' type='spicevmc'/>"
        case .filesystem: return filesystem(source: "/", target: "mount0")
        case .disk, .cdrom, .hostdev, .other: return nil
        }
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
