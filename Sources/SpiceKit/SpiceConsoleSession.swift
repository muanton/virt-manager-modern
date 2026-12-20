import Foundation
import AppKit
import ConsoleKit
import SpiceShim

/// One guest display surface reported by the SPICE server.
public struct SpiceMonitor: Identifiable, Equatable, Sendable {
    public let channelId: Int
    public let monitorId: Int
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public var id: String { "\(channelId)-\(monitorId)" }

    public var label: String {
        if width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        return "Display"
    }

    init(_ info: VMMMonitorInfo) {
        channelId = Int(info.channel_id)
        monitorId = Int(info.monitor_id)
        x = Int(info.x)
        y = Int(info.y)
        width = Int(info.width)
        height = Int(info.height)
    }
}

/// Drives a SPICE console: opens the SSH tunnel (if needed), runs the spice-gtk
/// session on its own GLib thread, and publishes a live display `NSView`.
/// Mirrors `VNCSession` so the UI can treat the two consoles uniformly.
@MainActor
public final class SpiceConsoleSession: ObservableObject {
    public enum Status: Equatable {
        case idle, tunneling, connecting, connected, disconnected
        case failed(String)
    }

    @Published public private(set) var status: Status = .idle
    @Published public private(set) var displayView: NSView?
    @Published public private(set) var monitors: [SpiceMonitor] = []
    @Published public private(set) var selectedMonitorID: String?
    @Published public private(set) var glScanoutActive = false

    private var handle: OpaquePointer?            // VMMSpiceSession*
    private let bridge = SpiceBridge()
    private let clipboard = SpiceClipboard()
    private var tunnel: SSHTunnel?
    /// Bumped by every start/stop so a start still waiting on its tunnel when
    /// the user moves on (tab or VM switch) gives up instead of connecting.
    private var generation = 0

    public init() {}

    public func start(_ target: ConsoleTarget,
                      clipboardEnabled: Bool = true,
                      audioEnabled: Bool = true) async {
        guard canStart else { return }
        generation += 1
        let gen = generation
        status = .tunneling

        let host: String
        let port: Int
        do {
            if let sshHost = target.sshHost {
                let t = try SSHTunnel(sshHost: sshHost, sshUser: target.sshUser,
                                      sshPort: target.sshPort,
                                      remoteHost: target.remoteVNCHost, remotePort: target.vncPort)
                try t.start()
                try await t.waitUntilReady(timeout: 15)
                guard gen == generation else { t.stop(); return }
                tunnel = t
                host = "127.0.0.1"; port = t.localPort
            } else {
                host = target.remoteVNCHost; port = target.vncPort
            }
        } catch {
            if gen == generation { status = .failed(error.localizedDescription) }
            return
        }
        guard gen == generation else { return }
        // A retry after failure/disconnect: tear the previous shim session down
        // first rather than overwriting (and leaking) its handle.
        if let old = handle {
            clipboard.stop()
            vmm_spice_session_stop(old)
            handle = nil
        }

        status = .connecting
        bridge.beginSession()
        let view = SpiceDisplayView()
        view.bridge = bridge
        view.session = self
        bridge.view = view
        bridge.session = self
        bridge.clipboard = clipboard
        displayView = view

        var cb = VMMSpiceCallbacks()
        cb.ctx = Unmanaged.passUnretained(bridge).toOpaque()
        cb.primary_create = spicePrimaryCreate
        cb.primary_destroy = spicePrimaryDestroy
        cb.invalidate = spiceInvalidate
        cb.state = spiceState
        cb.clipboard_guest_grab = spiceClipboardGrab
        cb.clipboard_guest_request = spiceClipboardRequest
        cb.clipboard_guest_release = spiceClipboardRelease
        cb.clipboard_guest_data = spiceClipboardData
        cb.monitors_changed = spiceMonitorsChanged
        cb.gl_scanout_active = spiceGlScanoutActive

        handle = vmm_spice_session_create(host, Int32(port), target.password, cb)
        vmm_spice_audio_enable(handle, audioEnabled ? 1 : 0)
        vmm_spice_session_start(handle)
        clipboard.start(session: self, handle: handle, enabled: clipboardEnabled)
        refreshMonitors()
    }

    public func stop() {
        generation += 1
        clipboard.stop()
        if let handle { vmm_spice_session_stop(handle) }
        handle = nil
        bridge.cleanup()
        tunnel?.stop(); tunnel = nil
        displayView = nil
        monitors = []
        selectedMonitorID = nil
        glScanoutActive = false
        status = .idle
    }

    deinit {
        if let handle { vmm_spice_session_stop(handle) }
        tunnel?.stop()
    }

    // MARK: - Called back from the bridge

    func markConnected() { status = .connected }

    func handleState(connected: Bool, error: String?) {
        if let error {
            status = .failed(error)
        } else if !connected, status == .connected {
            status = .disconnected
        }
    }

    /// Input forwarding to the SPICE inputs channel (used by the display view).
    func sendKey(scancode: UInt32, down: Bool) {
        guard let handle else { return }
        vmm_spice_key(handle, scancode, down ? 1 : 0)
    }
    func sendMotion(x: Int, y: Int, buttonMask: Int32) {
        guard let handle else { return }
        vmm_spice_mouse_motion_abs(handle, Int32(x), Int32(y), buttonMask)
    }
    func sendButton(_ button: Int32, mask: Int32, down: Bool) {
        guard let handle else { return }
        vmm_spice_mouse_button(handle, button, mask, down ? 1 : 0)
    }
    func sendWheel(up: Bool, mask: Int32) {
        guard let handle else { return }
        vmm_spice_mouse_wheel(handle, up ? 1 : 0, mask)
    }

    /// Turns guest audio playback on/off for the running session.
    public func setAudioEnabled(_ enabled: Bool) {
        guard let handle else { return }
        vmm_spice_audio_enable(handle, enabled ? 1 : 0)
    }

    // MARK: - Multi-monitor

    public func refreshMonitors() {
        guard let handle else {
            monitors = []
            selectedMonitorID = nil
            return
        }
        // Synchronous on the main actor, like `stop()`: the shim call is a short
        // round-trip to the GLib thread. Running it from a detached task raced
        // `stop()`, which frees the session the call was still writing through.
        var buf = [VMMMonitorInfo](repeating: VMMMonitorInfo(), count: 16)
        let n = buf.withUnsafeMutableBufferPointer { ptr in
            vmm_spice_list_monitors(handle, ptr.baseAddress, Int32(ptr.count))
        }
        let list = (0..<Int(max(0, n))).map { SpiceMonitor(buf[$0]) }
        monitors = list
        if let selected = selectedMonitorID, list.contains(where: { $0.id == selected }) {
            return
        }
        selectedMonitorID = list.first?.id
    }

    public func selectMonitor(channelId: Int, monitorId: Int) {
        guard let handle else { return }
        let key = "\(channelId)-\(monitorId)"
        selectedMonitorID = key
        vmm_spice_select_monitor(handle, Int32(channelId), Int32(monitorId))
    }

    func handleMonitorsChanged() { refreshMonitors() }

    func handleGlScanoutActive(_ active: Bool) { glScanoutActive = active }

    private var canStart: Bool {
        switch status {
        case .idle, .disconnected, .failed: return true
        default: return false
        }
    }
}
