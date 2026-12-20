import AppKit

/// Renders the SPICE framebuffer and forwards mouse/keyboard input to the
/// inputs channel. Sized 1:1 with the framebuffer inside a scroll view.
public final class SpiceDisplayView: NSView {
    weak var bridge: SpiceBridge?
    weak var session: SpiceConsoleSession?

    private var fbWidth = 0
    private var fbHeight = 0
    private var buttonMask: Int32 = 0
    private var pressedModifiers: Set<UInt16> = []
    /// Non-modifier keys currently held in the guest (released on focus loss).
    private var pressedKeys: Set<UInt16> = []
    /// Trackpad scroll distance not yet turned into wheel clicks.
    private var scrollRemainder: CGFloat = 0
    private var trackingAreaRef: NSTrackingArea?

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override func becomeFirstResponder() -> Bool { true }
    // The view fills its pane; the framebuffer is scaled to fit (never drives layout).
    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    func primaryChanged(width: Int, height: Int) {
        fbWidth = width; fbHeight = height
        refreshDisplay()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refreshDisplay()
    }

    public override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        refreshDisplay()
    }

    /// Pushes the current framebuffer into the layer. Safe to call after reparenting
    /// or fullscreen resize (draw-based rendering breaks when the view is layer-backed).
    ///
    /// Geometry matches `imageRect` exactly (and RoyalVNCKit's VNC view): one
    /// guest pixel is one point, downscaled to fit when the pane is smaller,
    /// upscaled only in fullscreen. The layer's `contentsScale` stays 1 — with
    /// the Retina factor (2) a centred framebuffer rendered at half size, and
    /// clicks landed in the wrong place.
    public func refreshDisplay() {
        wantsLayer = true
        guard let layer else { return }
        layer.frame = bounds
        layer.backgroundColor = NSColor.black.cgColor
        layer.isOpaque = true
        layer.masksToBounds = true
        layer.contentsScale = 1
        guard fbWidth > 0, fbHeight > 0, bounds.width > 0, bounds.height > 0 else {
            layer.contents = nil
            return
        }
        if displayScale < 1 || isFullscreen {
            layer.contentsGravity = .resizeAspect
            layer.magnificationFilter = .linear
        } else {
            // Exactly 1 px → 1 pt (2×2 device pixels on Retina): keep it sharp.
            layer.contentsGravity = .center
            layer.magnificationFilter = .nearest
        }
        layer.minificationFilter = .trilinear
        layer.contents = bridge?.makeImage()
    }

    private var isFullscreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    /// Points per guest pixel: fit to the view, never enlarged outside fullscreen.
    private var displayScale: CGFloat {
        guard fbWidth > 0, fbHeight > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        let fit = min(bounds.width / CGFloat(fbWidth), bounds.height / CGFloat(fbHeight))
        return isFullscreen ? fit : min(1, fit)
    }

    /// Where the framebuffer is drawn within the bounds (centred, letterboxed).
    private var imageRect: CGRect {
        guard fbWidth > 0, fbHeight > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = displayScale
        let w = CGFloat(fbWidth) * scale, h = CGFloat(fbHeight) * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    // MARK: - Mouse

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func framebufferPoint(_ event: NSEvent) -> (Int, Int) {
        let p = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return (0, 0) }
        let fx = (p.x - rect.minX) / rect.width * CGFloat(fbWidth)
        let fy = (p.y - rect.minY) / rect.height * CGFloat(fbHeight)
        let x = min(max(0, Int(fx)), max(0, fbWidth - 1))
        let y = min(max(0, Int(fy)), max(0, fbHeight - 1))
        return (x, y)
    }

    private func sendMotion(_ event: NSEvent) {
        let (x, y) = framebufferPoint(event)
        session?.sendMotion(x: x, y: y, buttonMask: buttonMask)
    }

    public override func mouseMoved(with event: NSEvent)      { sendMotion(event) }
    public override func mouseDragged(with event: NSEvent)    { sendMotion(event) }
    public override func rightMouseDragged(with event: NSEvent) { sendMotion(event) }
    public override func otherMouseDragged(with event: NSEvent) { sendMotion(event) }

    public override func mouseDown(with event: NSEvent)  { pressButton(1, mask: 1, event: event) }
    public override func mouseUp(with event: NSEvent)    { releaseButton(1, mask: 1, event: event) }
    public override func rightMouseDown(with event: NSEvent) { pressButton(3, mask: 4, event: event) }
    public override func rightMouseUp(with event: NSEvent)   { releaseButton(3, mask: 4, event: event) }
    public override func otherMouseDown(with event: NSEvent) {
        let (button, mask) = Self.otherButton(event)
        pressButton(button, mask: mask, event: event)
    }
    public override func otherMouseUp(with event: NSEvent) {
        let (button, mask) = Self.otherButton(event)
        releaseButton(button, mask: mask, event: event)
    }

    /// Middle (NSEvent button 2) and the back/forward side buttons (3, 4) as
    /// SPICE MIDDLE / SIDE / EXTRA — previously every extra button was "middle".
    private static func otherButton(_ event: NSEvent) -> (Int32, Int32) {
        switch event.buttonNumber {
        case 3: return (6, 1 << 5)   // SPICE_MOUSE_BUTTON_SIDE
        case 4: return (7, 1 << 6)   // SPICE_MOUSE_BUTTON_EXTRA
        default: return (2, 1 << 1)  // SPICE_MOUSE_BUTTON_MIDDLE
        }
    }

    private func pressButton(_ button: Int32, mask: Int32, event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMotion(event)
        buttonMask |= mask
        session?.sendButton(button, mask: buttonMask, down: true)
    }

    private func releaseButton(_ button: Int32, mask: Int32, event: NSEvent) {
        buttonMask &= ~mask
        session?.sendButton(button, mask: buttonMask, down: false)
    }

    /// Wheel mice send one event per notch; trackpads send a stream of tiny
    /// precise deltas (plus momentum). Sending a wheel click per trackpad event
    /// flung the guest hundreds of lines, so accumulate ~one notch per click.
    public override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard event.hasPreciseScrollingDeltas else {
            if dy != 0 { session?.sendWheel(up: dy > 0, mask: buttonMask) }
            return
        }
        if event.phase == .began { scrollRemainder = 0 }
        scrollRemainder += dy
        let notch: CGFloat = 16
        var clicks = 0
        while abs(scrollRemainder) >= notch, clicks < 8 {
            let up = scrollRemainder > 0
            session?.sendWheel(up: up, mask: buttonMask)
            scrollRemainder -= up ? notch : -notch
            clicks += 1
        }
    }

    // MARK: - Keyboard

    public override func keyDown(with event: NSEvent) {
        guard let sc = SpiceKeymap.scancode(forMacKeyCode: event.keyCode) else { return }
        session?.sendKey(scancode: sc, down: true)
        if event.modifierFlags.contains(.command) {
            // AppKit never delivers keyUp for a key pressed while ⌘ is held,
            // which left it stuck down in the guest — release it right away.
            session?.sendKey(scancode: sc, down: false)
        } else {
            pressedKeys.insert(event.keyCode)
        }
    }

    public override func keyUp(with event: NSEvent) {
        pressedKeys.remove(event.keyCode)
        if let sc = SpiceKeymap.scancode(forMacKeyCode: event.keyCode) {
            session?.sendKey(scancode: sc, down: false)
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        let kc = event.keyCode
        guard let sc = SpiceKeymap.scancode(forMacKeyCode: kc) else { return }

        // Caps Lock is a toggle on macOS (one event per physical tap); emulate a
        // tap so the guest toggles its own caps state.
        if kc == 0x39 {
            session?.sendKey(scancode: sc, down: true)
            session?.sendKey(scancode: sc, down: false)
            return
        }
        guard let mask = Self.deviceModifierMask[kc] else { return }

        // Use the per-key (left/right) device bits for the new state rather than
        // toggling: after ⌘-Tabbing back, the release of a ⌘ pressed elsewhere
        // must not be mistaken for a press (it then stayed down in the guest).
        let isDown = (event.modifierFlags.rawValue & mask) != 0
        if isDown, !pressedModifiers.contains(kc) {
            pressedModifiers.insert(kc)
            session?.sendKey(scancode: sc, down: true)
        } else if !isDown, pressedModifiers.contains(kc) {
            pressedModifiers.remove(kc)
            session?.sendKey(scancode: sc, down: false)
        }
    }

    /// IOKit `NX_DEVICE*KEYMASK` bits carried in `NSEvent.modifierFlags`.
    private static let deviceModifierMask: [UInt16: UInt] = [
        0x3B: 0x0001,  // left control
        0x38: 0x0002,  // left shift
        0x3C: 0x0004,  // right shift
        0x37: 0x0008,  // left command
        0x36: 0x0010,  // right command
        0x3A: 0x0020,  // left option
        0x3D: 0x0040,  // right option
        0x3E: 0x2000,  // right control
    ]

    /// Releases every modifier we believe is held. Called when the console loses
    /// keyboard focus so a modifier can't get "stuck down" in the guest (e.g.
    /// holding Shift, then Cmd-Tabbing away — the key-up never reaches us).
    private func releaseHeldModifiers() {
        for kc in pressedKeys {
            if let sc = SpiceKeymap.scancode(forMacKeyCode: kc) {
                session?.sendKey(scancode: sc, down: false)
            }
        }
        pressedKeys.removeAll()
        for kc in pressedModifiers {
            if let sc = SpiceKeymap.scancode(forMacKeyCode: kc) {
                session?.sendKey(scancode: sc, down: false)
            }
        }
        pressedModifiers.removeAll()
    }

    public override func resignFirstResponder() -> Bool {
        releaseHeldModifiers()
        return super.resignFirstResponder()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(focusLost),
                name: NSWindow.didResignKeyNotification, object: window)
        }
        DispatchQueue.main.async { [weak self] in self?.refreshDisplay() }
    }

    @objc private func focusLost() { releaseHeldModifiers() }

    deinit { NotificationCenter.default.removeObserver(self) }
}