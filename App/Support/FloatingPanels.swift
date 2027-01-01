import AppKit
import SwiftUI

// What the small windows above the other apps have in common: status indicator, preview, hint.

/// Never takes the keyboard focus, whatever is clicked in it. That alone does not keep the app
/// inactive: the panel has to be made with `.nonactivatingPanel` as well.
final class FocuslessPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The window is never active. Without this, the first click would only be taken as "activate".
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

extension NSPanel {
    /// Fades the panel in or out, or switches at once if the user wants less motion.
    func fade(to alpha: CGFloat, then finish: @escaping @MainActor () -> Void = {}) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            alphaValue = alpha
            finish()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            animator().alphaValue = alpha
        } completionHandler: {
            // AppKit calls this on the main thread.
            MainActor.assumeIsolated(finish)
        }
    }
}

extension NSScreen {
    static var withPointer: NSScreen? {
        screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? main
    }
}

extension NSImage {
    /// Cuts material and shadow to shape. Its middle stretches with the size of the window.
    static func cornerMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
