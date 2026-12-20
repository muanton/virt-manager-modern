import CLibvirt
import Foundation

/// A key combination injected into a guest with `virDomainSendKey`. Works for
/// every console protocol (SPICE, VNC, none at all) because QEMU injects it
/// directly — the way to deliver chords macOS would otherwise intercept or
/// that a Mac keyboard can't type (Ctrl+Alt+Del, Ctrl+Alt+F2, SysRq…).
public struct GuestKeyCombo: Sendable, Hashable, Identifiable {
    public let label: String
    /// Linux input-event keycodes (`KEY_*`), pressed together.
    public let linuxKeycodes: [UInt32]
    public var id: String { label }

    public init(label: String, linuxKeycodes: [UInt32]) {
        self.label = label
        self.linuxKeycodes = linuxKeycodes
    }

    // Linux input-event codes (include/uapi/linux/input-event-codes.h).
    private static let ctrl: UInt32 = 29, alt: UInt32 = 56, del: UInt32 = 111
    private static let backspace: UInt32 = 14, sysrq: UInt32 = 99, leftMeta: UInt32 = 125
    private static let fKeys: [UInt32] = [59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88]

    public static let ctrlAltDel = GuestKeyCombo(label: "Ctrl+Alt+Delete", linuxKeycodes: [ctrl, alt, del])
    public static let ctrlAltBackspace = GuestKeyCombo(label: "Ctrl+Alt+Backspace",
                                                       linuxKeycodes: [ctrl, alt, backspace])
    public static let printScreen = GuestKeyCombo(label: "Print Screen", linuxKeycodes: [sysrq])
    public static let superKey = GuestKeyCombo(label: "Super (Windows key)", linuxKeycodes: [leftMeta])

    /// Ctrl+Alt+F1 … Ctrl+Alt+F12 (Linux virtual-terminal switching).
    public static let ctrlAltFunctionKeys: [GuestKeyCombo] = fKeys.enumerated().map { i, code in
        GuestKeyCombo(label: "Ctrl+Alt+F\(i + 1)", linuxKeycodes: [ctrl, alt, code])
    }
}

extension LibvirtConnection {
    /// Presses `combo` in the guest (all keys down together, held ~100 ms).
    public func sendKey(uuid: String, combo: GuestKeyCombo) async throws {
        try await run { conn in
            try Self.withDomain(conn, uuid: uuid) { dom in
                var codes = combo.linuxKeycodes
                let rc = codes.withUnsafeMutableBufferPointer { buf in
                    virDomainSendKey(dom, UInt32(VIR_KEYCODE_SET_LINUX.rawValue), 100,
                                     buf.baseAddress, Int32(buf.count), 0)
                }
                guard rc == 0 else {
                    throw LibvirtError.lastError(fallback: "Failed to send \(combo.label)")
                }
            }
        }
    }

    /// Asks the guest's virtio balloon driver to report memory statistics every
    /// `seconds` (live only — reverts to the saved setting on the next boot).
    /// Without it libvirt only knows the QEMU process RSS on the host, which
    /// says nothing about how much memory the guest is actually using.
    public func enableMemoryStatsPolling(uuid: String, seconds: Int32 = 5) async throws {
        try await run { conn in
            try Self.withDomain(conn, uuid: uuid) { dom in
                guard virDomainSetMemoryStatsPeriod(
                        dom, seconds, UInt32(VIR_DOMAIN_AFFECT_LIVE.rawValue)) == 0 else {
                    throw LibvirtError.lastError(fallback: "Failed to enable memory statistics")
                }
            }
        }
    }
}
