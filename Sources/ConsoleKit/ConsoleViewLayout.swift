import AppKit
import RoyalVNCKit

/// Refreshes a live console view after an external resize (detached window, fullscreen).
public func refreshConsoleViewAfterResize(_ view: NSView) {
    if let vnc = view as? VNCCAFramebufferView {
        vnc.refreshDisplayAfterResize()
    }
}

extension VNCCAFramebufferView {
    /// Re-applies layer scaling when Auto Layout resizes the view (bypasses `frame` setter).
    ///
    /// Scaling is left entirely to RoyalVNCKit: its mouse mapping assumes one
    /// framebuffer pixel per point (`contentsScale` 1), downscaled to fit but
    /// never enlarged. Overriding `contentsScale` with the Retina factor made a
    /// centred framebuffer render at half size with clicks landing elsewhere,
    /// and forcing an aspect-fill in fullscreen broke the pointer the same way.
    func refreshDisplayAfterResize() {
        guard settings.isScalingEnabled, let layer else { return }
        layer.frame = bounds
        layer.contentsScale = 1
        // RoyalVNCKit only updates gravity in the `frame` setter.
        let current = frame
        frame = CGRect(origin: current.origin, size: bounds.size)
    }
}
