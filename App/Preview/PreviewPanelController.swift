import AppKit
import LocDictCore
import Observation
import SwiftUI

/// Shows the text of a dictation in a small window while the user is still speaking. Keep one for
/// the life of the app.
///
/// The window never takes the keyboard focus: the text is inserted where the user writes. Its
/// place and size belong to the user. The app sets them only when the window appears.
@MainActor
final class PreviewPanelController: NSObject, NSWindowDelegate {
    /// Until the user has given the window a place: bottom right, so far from the edges.
    private static let margin: CGFloat = 24
    static let firstSize = NSSize(width: 460, height: 150)
    private static let minimumSize = NSSize(width: 240, height: 72)
    /// The frame the user gave the window, in the defaults of the app.
    private static let frameKey = "PreviewWindowFrame"

    private var updates: Task<Void, Never>?
    private var latest = Snapshot()
    private var panel: NSPanel?
    private let contents = PreviewViewController()
    private var isShown = false
    /// The frame before the user took hold of the window.
    private var restingFrame = NSRect.zero
    /// Waits for the user to let go of the window, then stores its frame.
    private var userChange: Task<Void, Never>?

    private struct Snapshot: Equatable {
        var text: LivePreviewText?
        var textSize = 0.0
        var language = InterfaceLanguage.system

        init() {}

        @MainActor
        init(_ model: AppModel) {
            text = model.previewWindowText
            textSize = model.settings.previewTextSize
            language = model.settings.interfaceLanguage
        }
    }

    init(model: AppModel) {
        super.init()
        updates = Task { [weak self, model] in
            for await snapshot in Observations({ Snapshot(model) }) {
                self?.update(to: snapshot)
            }
        }
    }

    isolated deinit {
        updates?.cancel()
        userChange?.cancel()
    }

    private func update(to new: Snapshot) {
        guard new != latest else { return }
        latest = new
        if let text = new.text {
            show(text)
        } else {
            hide()
        }
    }

    // MARK: - Panel

    private func show(_ text: LivePreviewText) {
        let panel = panel ?? makePanel()
        self.panel = panel
        // Not visible. VoiceOver reads it as the name of the window.
        panel.title = latest.language.string("Text Preview")
        contents.show(text, textSize: latest.textSize)

        guard !isShown else { return }
        isShown = true
        place(panel)
        // In front of the other windows, but neither active nor key.
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        panel.fade(to: 1)
    }

    private func hide() {
        guard isShown, let panel else { return }
        isShown = false
        panel.fade(to: 0) { [weak self] in
            // It may be back already.
            guard let self, !isShown else { return }
            self.panel?.orderOut(nil)
            // The text lives no longer than it is on screen.
            contents.show(LivePreviewText(finished: ""), textSize: latest.textSize)
        }
    }

    private func makePanel() -> NSPanel {
        // The style is given here: added later, `.nonactivatingPanel` has no effect, and a click
        // on the panel would activate this app.
        let panel = FocuslessPanel(
            contentRect: NSRect(origin: .zero, size: Self.firstSize),
            styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: true)
        // Not as `contentViewController`: with one, the window would follow the size of its contents.
        panel.contentView = contents.view
        panel.minSize = Self.minimumSize
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        // On every desktop, and above apps in full screen.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.hasShadow = true
        panel.alphaValue = 0
        StatusPanelController.style(panel)
        panel.delegate = self
        return panel
    }

    // MARK: - Place and size

    /// Where the user left the window, if it can be reached there. Otherwise the first place,
    /// which is not stored: the screen the user chose may come back.
    private func place(_ panel: NSPanel) {
        let stored = UserDefaults.standard.string(forKey: Self.frameKey).map(NSRectFromString)
        if let stored, Self.isReachable(stored, in: Self.reachableAreas) {
            panel.setFrame(stored, display: true)
        } else if let area = NSScreen.withPointer?.visibleFrame {
            let origin = NSPoint(x: area.maxX - Self.firstSize.width - Self.margin, y: area.minY + Self.margin)
            panel.setFrame(NSRect(origin: origin, size: Self.firstSize), display: true)
        }
        // `windowDidMove` may have taken this for the user, who can be busy with the mouse elsewhere.
        userChange?.cancel()
        userChange = nil
        restingFrame = panel.frame
    }

    /// Where a window can be taken hold of: the screens without the menu bar. The Dock is no
    /// obstacle, a narrow window may lie next to it.
    private static var reachableAreas: [NSRect] {
        NSScreen.screens.map { screen in
            var area = screen.frame
            area.size.height = screen.visibleFrame.maxY - area.minY
            return area
        }
    }

    /// Whether enough of a window with this frame can be seen on one of the screens to take hold of it.
    static func isReachable(_ frame: NSRect, in visibleAreas: [NSRect]) -> Bool {
        visibleAreas.contains { area in
            let visible = area.intersection(frame)
            return visible.width >= 80 && visible.height >= 40
        }
    }

    /// Stores the frame once the mouse button is up, if it is another one than before.
    private func storeFrameWhenReleased() {
        guard userChange == nil else { return }
        userChange = Task { [weak self] in
            // The state of the button runs ahead of the events, and the last step of a movement
            // may be reported after it is up: the button has to be up for two looks in a row.
            var calm = 0
            while calm < 2 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                calm = Self.isMouseButtonDown ? 0 : calm + 1
            }
            guard let self else { return }
            userChange = nil
            guard let panel, panel.frame != restingFrame else { return }
            restingFrame = panel.frame
            UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.frameKey)
        }
    }

    private static var isMouseButtonDown: Bool { NSEvent.pressedMouseButtons & 1 != 0 }

    private func userTakesHold() {
        guard userChange == nil, let panel else { return }
        restingFrame = panel.frame
        storeFrameWhenReleased()
    }

    // AppKit reports these two only when the user starts to move or resize the window.
    func windowWillMove(_ notification: Notification) { userTakesHold() }
    func windowWillStartLiveResize(_ notification: Notification) { userTakesHold() }

    // In case a drag began without the report above. This one also comes when the app places the
    // window (see `place`), and when the system moves it because a screen is gone: no mouse button
    // is down then.
    func windowDidMove(_ notification: Notification) {
        if Self.isMouseButtonDown { storeFrameWhenReleased() }
    }

    func windowDidResize(_ notification: Notification) {
        panel?.invalidateShadow()
    }
}

/// The rounded area with the system's material, and the text in it.
@MainActor
final class PreviewViewController: NSViewController {
    private let hosting = FirstClickHostingView(
        rootView: PreviewView(text: LivePreviewText(finished: ""), textSize: AppSettings.previewTextSizeRange.lowerBound))

    override func loadView() {
        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        // The app is never active while the user dictates into another one.
        background.state = .active
        background.maskImage = .cornerMask(radius: PreviewView.cornerRadius)
        // The text fits itself to the window, never the other way round: no size of its own, and no
        // constraints that could pull at the window.
        hosting.sizingOptions = []
        hosting.frame = background.bounds
        hosting.autoresizingMask = [.width, .height]
        background.addSubview(hosting)
        view = background
    }

    func show(_ text: LivePreviewText, textSize: Double) {
        hosting.rootView = PreviewView(text: text, textSize: textSize)
    }
}
