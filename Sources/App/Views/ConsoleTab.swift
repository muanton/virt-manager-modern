import SwiftUI
import AppKit
import LibvirtKit
import DomainModel
import ConsoleKit
import SpiceKit

struct ConsoleTab: View {
    @EnvironmentObject private var preferences: AppPreferences
    @ObservedObject var session: ConnectionSession
    let domain: DomainSummary
    // Owned by DomainDetailView so the connection persists across tab switches.
    @ObservedObject var vnc: VNCSession
    @ObservedObject var spice: SpiceConsoleSession
    @State private var graphics: GraphicsInfo?
    @State private var hasSerialDevice = false
    @State private var consoleMode = "graphical"   // graphical | serial
    @State private var videoModel: String?
    @State private var loaded = false
    @State private var loadError: String?
    @State private var showQXLBanner = true
    @State private var showGlBanner = true
    @State private var graphicsGlEnabled = false
    @State private var switching = false
    @State private var switchResult: String?
    @State private var glSwitchResult: String?
    @State private var connectedForDomainID: Int32 = -2
    @State private var monitorPickerID = ""
    /// Set when the console can't be reached at all (e.g. a TLS connection to
    /// a VM whose graphics listen only on the host's loopback).
    @State private var consoleError: String?
    @State private var sendKeyError: String?
    @StateObject private var detach = ConsoleDetachController()

    var body: some View {
        // Everything — banner included — lives inside the GeometryReader, which
        // accepts any proposed size. Nothing here can report a minimum height to
        // the window (the banner's wrapping text once blew the layout up to
        // ~1900pt during the min-size probe, centering the whole split view and
        // pushing the sidebar off-screen).
        GeometryReader { geo in
            VStack(spacing: 0) {
                if showQXLBanner, videoModel == "qxl" { qxlBanner }
                if showGlBanner, needsGlBanner { glBanner }
                if domain.state.isActive, graphics != nil, hasSerialDevice {
                    Picker("", selection: $consoleMode) {
                        Text("Display").tag("graphical")
                        Text("Serial").tag("serial")
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .padding(.vertical, 6)
                }
                ZStack { content }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .background(consoleConnected ? Color.black : Color.clear)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: taskKey) { await prepare() }
        .onDisappear { detach.reattach() }
        .onChange(of: preferences.spiceAudioEnabled) { _, on in spice.setAudioEnabled(on) }
        .onChange(of: vnc.framebufferView) { _, newView in
            if detach.isDetached, let newView { detach.replaceConsoleView(with: newView) }
        }
        .toolbar { consoleToolbar }
        .alert("Couldn't Send Key", isPresented: Binding(
            get: { sendKeyError != nil }, set: { if !$0 { sendKeyError = nil } })) {
            Button("OK", role: .cancel) { sendKeyError = nil }
        } message: { Text(sendKeyError ?? "") }
    }

    private func sendKey(_ combo: GuestKeyCombo) {
        Task {
            do { try await session.sendKey(uuid: domain.uuid, combo: combo) }
            catch { sendKeyError = error.localizedDescription }
        }
    }

    @ToolbarContentBuilder
    private var consoleToolbar: some ToolbarContent {
        if domain.state.isActive, consoleConnected {
            ToolbarItem(placement: .automatic) {
                Menu {
                    SendKeyItems { sendKey($0) }
                } label: {
                    Label("Send Key", systemImage: "keyboard")
                }
                .help("Send a key combination macOS would intercept (Ctrl+Alt+Del, Ctrl+Alt+F2…)")
            }
        }
        if consoleConnected, !showSerial {
            ToolbarItemGroup(placement: .automatic) {
                if spice.status == .connected, spice.monitors.count > 1 {
                    Picker("Monitor", selection: $monitorPickerID) {
                        ForEach(Array(spice.monitors.enumerated()), id: \.element.id) { index, monitor in
                            Text("Monitor \(index + 1) (\(monitor.label))").tag(monitor.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220)
                    .onChange(of: monitorPickerID) { _, newValue in
                        guard let monitor = spice.monitors.first(where: { $0.id == newValue }) else { return }
                        spice.selectMonitor(channelId: monitor.channelId, monitorId: monitor.monitorId)
                    }
                    .onChange(of: spice.selectedMonitorID) { _, newValue in
                        if let newValue, newValue != monitorPickerID {
                            monitorPickerID = newValue
                        }
                    }
                    .onAppear {
                        if let selected = spice.selectedMonitorID {
                            monitorPickerID = selected
                        }
                    }
                }
                if detach.isDetached {
                    Button { detach.reattach() } label: {
                        Label("Reattach", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .help("Move the console back into this tab")
                } else if spice.status == .connected || vnc.status == .connected {
                    Button { detachConsole() } label: {
                        Label("Detach", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .help("Open the console in a separate window")
                }
                if detach.isDetached {
                    Button { detach.toggleFullscreen() } label: {
                        Label("Fullscreen", systemImage: "arrow.up.left.and.bottomright.rectangle")
                    }
                    .help("Toggle fullscreen on the detached window")
                }
            }
        }
    }

    private func detachConsole() {
        let view = spice.displayView ?? vnc.framebufferView
        guard let view else { return }
        detach.detach(view: view, title: "\(domain.name) — Console") { [vnc, spice] in
            if view === vnc.framebufferView {
                vnc.refreshDisplay()
            } else if view === spice.displayView, let spiceView = view as? SpiceDisplayView {
                spiceView.refreshDisplay()
            }
        }
    }

    private var needsGlBanner: Bool {
        graphics?.kind == .spice && (graphicsGlEnabled || spice.glScanoutActive)
    }

    // MARK: - QXL warning

    private var qxlBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("This VM uses the QXL video device").font(.callout).bold()
                Text("QXL can freeze the console under heavy output on Ubuntu 5.15+ kernels. "
                   + "Switching to virtio-gpu fixes it (takes effect after the VM is fully "
                   + "powered off and started).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let switchResult {
                    Text(switchResult).font(.caption).foregroundStyle(.green)
                }
            }
            Spacer()
            Button(switching ? "Switching…" : "Switch to virtio-gpu") {
                Task { await switchToVirtio() }
            }
            .disabled(switching)
            Button { showQXLBanner = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }

    private var glBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("OpenGL scanout is enabled").font(.callout).bold()
                Text("The native console cannot render virtio-gpu GL scanout over a remote "
                   + "SPICE tunnel. Disable OpenGL on the graphics device to use the standard "
                   + "framebuffer (power-cycle the VM after changing).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let glSwitchResult {
                    Text(glSwitchResult).font(.caption).foregroundStyle(.green)
                }
            }
            Spacer()
            Button(switching ? "Saving…" : "Disable OpenGL") {
                Task { await disableGraphicsGl() }
            }
            .disabled(switching)
            Button { showGlBanner = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }

    private func disableGraphicsGl() async {
        switching = true
        defer { switching = false }
        do {
            // Edit the saved definition — the live XML carries runtime-only state.
            let xml = try await session.editingDomainXML(uuid: domain.uuid)
            let cfg = try DomainConfig(xml: xml)
            guard let newXML = cfg.xmlDisablingGraphicsGl() else {
                glSwitchResult = "Couldn't read the VM's graphics configuration."
                return
            }
            _ = try await session.defineXML(newXML)
            graphicsGlEnabled = false
            glSwitchResult = "OpenGL disabled. Shut down and start the VM to apply."
        } catch {
            glSwitchResult = error.localizedDescription
        }
    }

    private func switchToVirtio() async {
        switching = true
        defer { switching = false }
        do {
            // Edit the saved definition — the live XML carries runtime-only state.
            let xml = try await session.editingDomainXML(uuid: domain.uuid)
            let cfg = try DomainConfig(xml: xml)
            guard let newXML = cfg.xmlSwitchingVideoToVirtio() else {
                switchResult = "Couldn't read the VM's video configuration."
                return
            }
            _ = try await session.defineXML(newXML)
            videoModel = "virtio"
            switchResult = "Switched to virtio-gpu. Power-cycle the VM (Shut Down → Start) to apply."
        } catch {
            switchResult = error.localizedDescription
        }
    }

    // Drive the view from the (persistent) session status rather than the
    // transient @State, which resets when the tab is re-shown.
    private var spiceActive: Bool {
        switch spice.status { case .idle, .disconnected: return false; default: return true }
    }
    private var vncActive: Bool {
        switch vnc.status { case .idle, .disconnected: return false; default: return true }
    }
    private var consoleActive: Bool { spiceActive || vncActive }

    @ViewBuilder private var content: some View {
        if !domain.state.isActive {
            ContentUnavailableView("VM is not running", systemImage: "display",
                description: Text("Start the VM to open its console."))
        } else if showSerial {
            SerialConsoleView(session: session, uuid: domain.uuid)
                .id(domain.uuid)
        } else if detach.isDetached {
            ContentUnavailableView("Console Detached", systemImage: "rectangle.on.rectangle",
                description: Text("The display is open in a separate window. Click Reattach to bring it back here."))
        } else if let consoleError {
            failure(consoleError)
        } else if spiceActive {
            spiceContent
        } else if vncActive {
            vncContent
        } else if loaded, let g = graphics, g.kind != .vnc, g.kind != .spice {
            ContentUnavailableView("Unsupported console (\(g.kind.rawValue.uppercased()))",
                systemImage: "display",
                description: Text("Only VNC and SPICE consoles are supported."))
        } else if loaded, graphics == nil {
            ContentUnavailableView("No console", systemImage: "display.trianglebadge.exclamationmark",
                description: Text(loadError ?? "This VM has no graphics or serial console device."))
        } else {
            overlay("Preparing console…")
        }
    }

    // MARK: - VNC

    @ViewBuilder private var vncContent: some View {
        switch vnc.status {
        case .connected:
            if let view = vnc.framebufferView { ConsoleNSView(nsView: view) }
        case .tunneling: overlay("Opening SSH tunnel…")
        case .connecting: overlay("Connecting…")
        case .failed(let m): failure(m)
        case .disconnected: failure("The VNC server closed the connection.")
        case .idle: overlay("Starting…")
        }
    }

    // MARK: - SPICE

    @ViewBuilder private var spiceContent: some View {
        switch spice.status {
        case .connected:
            if let view = spice.displayView { ConsoleNSView(nsView: view) }
        case .tunneling: overlay("Opening SSH tunnel…")
        case .connecting: overlay("Negotiating SPICE…")
        case .failed(let m): failure(m)
        case .disconnected: failure("The SPICE server closed the connection.")
        case .idle: overlay("Starting…")
        }
    }

    // MARK: - Shared chrome

    private var consoleConnected: Bool {
        vnc.status == .connected || spice.status == .connected || showSerial
    }

    /// Serial is shown for headless VMs automatically, or when the user picks
    /// it on a VM that has both a display and a serial device.
    private var showSerial: Bool {
        hasSerialDevice && (graphics == nil || consoleMode == "serial")
    }

    /// Includes domainID so a guest reboot (new runtime id) forces a fresh console.
    private var taskKey: String {
        "\(domain.uuid)-\(domain.state.rawValue)-\(domain.domainID)"
    }

    private func overlay(_ text: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func failure(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle).foregroundStyle(.orange)
            Text("Console connection failed").font(.headline)
            Text(msg).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("Retry") { consoleError = nil; Task { await prepare(force: true) } }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    // MARK: - Setup

    private func prepare(force: Bool = false) async {
        guard domain.state.isActive else {
            vnc.stop(); spice.stop()
            connectedForDomainID = -2
            return
        }

        // Always refresh graphics + video model (cheap) so the QXL banner is
        // shown reliably even when returning to an already-connected console.
        let xml: String
        do {
            xml = try await session.domainXML(uuid: domain.uuid)
        } catch {
            loadError = error.localizedDescription; loaded = true; return
        }
        let cfg = try? DomainConfig(xml: xml)
        let g = cfg?.graphics
        graphics = g
        graphicsGlEnabled = g?.glEnabled ?? false
        videoModel = cfg?.videoModel
        hasSerialDevice = cfg?.deviceList().contains {
            $0.kind == .serial || $0.kind == .console
        } ?? false
        loaded = true
        if showSerial { return }   // serial path needs no tunnel/VNC/SPICE

        let needsReconnect = force || connectedForDomainID != domain.domainID
        if !needsReconnect, consoleActive { return }

        if detach.isDetached { detach.reattach() }
        vnc.stop(); spice.stop()
        connectedForDomainID = domain.domainID

        consoleError = nil
        guard let g, let port = g.port, port > 0 else { return }
        VMMLog.console.info("Opening \(g.kind.rawValue, privacy: .public) console for \(self.domain.name, privacy: .public)")
        let listen = g.listen ?? "127.0.0.1"
        let wildcard = listen == "0.0.0.0" || listen == "::"
        let loopback = listen.hasPrefix("127.") || listen == "::1" || listen == "localhost"
        let remoteHost: String
        if session.config.sshHost != nil {
            // Tunnelled: addresses are resolved on the libvirt host.
            remoteHost = wildcard ? "127.0.0.1" : listen
        } else if loopback {
            consoleError = "This VM's \(g.kind.rawValue.uppercased()) display only listens on the "
                + "host's loopback, which can't be reached over a TLS/TCP connection. Connect over "
                + "SSH to view it, or make the graphics device listen on a network address."
            return
        } else {
            // No SSH tunnel (TLS/TCP): connect straight to the host. A wildcard
            // listen means "the host itself" — not 127.0.0.1 on this Mac.
            remoteHost = wildcard ? (session.config.effectiveHost ?? listen) : listen
        }
        let target = ConsoleTarget(
            sshHost: session.config.sshHost,
            sshUser: session.config.sshUser,
            sshPort: session.config.sshPort,
            remoteVNCHost: remoteHost,
            vncPort: port,
            password: g.password)

        switch g.kind {
        case .vnc:
            await vnc.start(target, clipboardEnabled: preferences.vncClipboardEnabled)
        case .spice:
            await spice.start(target,
                              clipboardEnabled: preferences.spiceClipboardEnabled,
                              audioEnabled: preferences.spiceAudioEnabled)
        default:     break
        }
    }
}

/// Re-applies the console view's scaling whenever Auto Layout resizes it.
/// RoyalVNCKit only re-picks its gravity in its `frame` setter, which layout
/// bypasses — so without this a VNC console kept the scale mode it had when
/// first shown (clipped or tiny after the window was resized).
private final class ConsoleContainerView: NSView {
    override func layout() {
        super.layout()
        subviews.forEach(refreshConsoleViewAfterResize)
    }
}

/// Hosts a console NSView pinned to fill a container, so the (scaled-to-fit)
/// display never drives SwiftUI layout. The view scales the framebuffer itself.
private struct ConsoleNSView: NSViewRepresentable {
    let nsView: NSView

    func makeNSView(context: Context) -> NSView {
        let container = ConsoleContainerView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        pin(nsView, in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if nsView.superview !== container {
            // The console view may have been reparented into a standalone window
            // (Detach). Don't yank it back into this container — doing so during
            // the detach re-render orphans the view (it ends up in no window),
            // leaving the detached console black. Only adopt the view when it has
            // no other home.
            if let viewWindow = nsView.window, viewWindow !== container.window { return }
            container.subviews.forEach { $0.removeFromSuperview() }
            pin(nsView, in: container)
            // Grab keyboard focus once, when first attached — not on every update
            // (which would fight the sidebar/table for first responder).
            DispatchQueue.main.async { nsView.window?.makeFirstResponder(nsView) }
        }
    }

    private func pin(_ view: NSView, in container: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    /// Fill the proposed space; never report the framebuffer's (huge) size.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView,
                      context: Context) -> CGSize? {
        func dim(_ v: CGFloat?, _ fallback: CGFloat) -> CGFloat {
            guard let v, v.isFinite, v > 0 else { return fallback }
            return v
        }
        return CGSize(width: dim(proposal.width, 320), height: dim(proposal.height, 240))
    }
}
