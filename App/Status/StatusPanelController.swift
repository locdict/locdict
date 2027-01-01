import AppKit
import LocDictCore
import Observation
import SwiftUI

/// Follows the state of the app: shows it in the indicator on screen, passes it on to the menu
/// bar, and clears hints whose time is over. Keep one for the life of the app.
@MainActor
final class StatusPanelController {
    /// Distance to the edge of the screen.
    private static let margin: CGFloat = 24

    private let model: AppModel
    private let onChange: (StatusLine?) -> Void
    private var updates: Task<Void, Never>?
    private var hintTimer: (id: UUID, task: Task<Void, Never>)?
    /// A line whose time in the indicator is over, and the timer that ends that time.
    private var retiredLine: StatusLine?
    private var retirement: Task<Void, Never>?
    private var latest = Snapshot()
    /// While this runs, the indicator shows a sample if there is nothing else to show.
    private var sample: Task<Void, Never>?

    private var panel: NSPanel?
    private let contents = StatusViewController()
    private var isShown = false
    private var screen: NSScreen?

    private struct Snapshot: Equatable {
        var line: StatusLine?
        var noticeID: UUID?
        var isRecording = false
        var isIndicatorOn = false
        var scale = 1.0

        init() {}

        @MainActor
        init(_ model: AppModel) {
            line = model.statusLine
            noticeID = model.notice?.id
            isRecording = model.phase == .opening || model.phase == .recording
            isIndicatorOn = model.settings.showStatusIndicator
            scale = model.settings.statusIndicatorScale
        }
    }

    /// `onChange` receives the line at every change, also while the indicator is switched off.
    init(model: AppModel, onChange: @escaping (StatusLine?) -> Void) {
        self.model = model
        self.onChange = onChange
        updates = Task { [weak self, model] in
            for await snapshot in Observations({ Snapshot(model) }) {
                self?.update(to: snapshot)
            }
        }
    }

    isolated deinit {
        updates?.cancel()
        hintTimer?.task.cancel()
        retirement?.cancel()
        sample?.cancel()
    }

    private func update(to new: Snapshot) {
        let old = latest
        guard new != old else { return }
        latest = new

        let startsDictation = new.isRecording && !old.isRecording
        if startsDictation, let id = old.noticeID {
            // It was about the dictation before. Afterwards it would seem to be about this one.
            dismissNotice(id)
        }
        followHint(new.line?.hint)
        if new.line != old.line {
            onChange(new.line)
            followTimeInIndicator(of: new.line)
        }

        refresh(choosingScreen: startsDictation)
    }

    private func refresh(choosingScreen: Bool = false) {
        let line = latest.line == retiredLine ? nil : latest.line
        if latest.isIndicatorOn, let line = line ?? (sample == nil ? nil : Self.sampleLine) {
            show(line, choosingScreen: choosingScreen)
        } else {
            hide()
        }
    }

    /// A line that can hold for hours, such as a model that is not ready, leaves the indicator
    /// after its time. The symbol and the line in the menu stay.
    private func followTimeInIndicator(of line: StatusLine?) {
        retirement?.cancel()
        retirement = nil
        retiredLine = nil
        guard let line, let time = line.timeInIndicator else { return }
        retirement = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled, let self else { return }
            retiredLine = line
            refresh()
        }
    }

    // MARK: - Sample

    /// Does not claim that something is being recorded.
    private static let sampleLine = StatusLine(symbol: StatusLine.readySymbol, title: Bundle.main.appName)

    /// Shows how large the indicator is, for the slider in the settings. Every call starts the time anew.
    func showSample() {
        sample?.cancel()
        sample = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            sample = nil
            refresh()
        }
        refresh()
    }

    // MARK: - Hints

    /// A hint has its time from the moment it can be seen. One that arrives during a dictation
    /// waits until the dictation is over.
    private func followHint(_ hint: StatusLine.Hint?) {
        guard hint?.id != hintTimer?.id else { return }
        hintTimer?.task.cancel()
        hintTimer = hint.map { hint in
            (hint.id, Task { [weak self] in
                try? await Task.sleep(for: hint.duration)
                guard !Task.isCancelled else { return }
                self?.dismissNotice(hint.id)
            })
        }
    }

    /// Clears this hint, never a newer one.
    private func dismissNotice(_ id: UUID) {
        guard model.notice?.id == id else { return }
        model.actions.dismissNotice()
    }

    // MARK: - Panel

    private func show(_ line: StatusLine, choosingScreen: Bool) {
        let panel = panel ?? makePanel()
        self.panel = panel
        contents.show(line, scale: latest.scale)
        panel.setContentSize(contents.view.fittingSize)
        // The screen with the pointer. After that the indicator stays where it is, so it does not
        // jump during a dictation.
        if !isShown || choosingScreen || !NSScreen.screens.contains(where: { $0 == screen }) {
            screen = .withPointer
        }
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: area.maxX - panel.frame.width - Self.margin,
                y: (area.midY - panel.frame.height / 2).rounded()))
        }
        panel.invalidateShadow()

        guard !isShown else { return }
        isShown = true
        // In front of the other windows, but neither active nor key.
        panel.orderFrontRegardless()
        panel.fade(to: 1)
    }

    private func hide() {
        guard isShown, let panel else { return }
        isShown = false
        panel.fade(to: 0) { [weak self] in
            // It may be back already.
            guard let self, !isShown else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentViewController = contents
        panel.level = .floating
        // On every desktop, and above apps in full screen.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Clicks go to what is below.
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.hasShadow = true
        panel.alphaValue = 0
        Self.style(panel)
        return panel
    }

    /// Nothing of the window itself is visible, only its contents.
    static func style(_ window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = .clear
    }
}

/// The capsule with the system's material, and the status in it.
@MainActor
final class StatusViewController: NSViewController {
    private var hosting: NSHostingView<StatusView>?
    private var scale = 1.0

    override func loadView() {
        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        // The app is never active while the indicator is on screen.
        background.state = .active
        background.maskImage = Self.mask(scale: scale)
        view = background
    }

    func show(_ line: StatusLine, scale: Double) {
        if scale != self.scale {
            self.scale = scale
            (view as? NSVisualEffectView)?.maskImage = Self.mask(scale: scale)
        }
        if let hosting {
            hosting.rootView = StatusView(line: line, scale: scale)
        } else {
            let hosting = NSHostingView(rootView: StatusView(line: line, scale: scale))
            hosting.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: view.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            self.hosting = hosting
        }
    }

    private static func mask(scale: Double) -> NSImage {
        .cornerMask(radius: StatusView.cornerRadius * scale)
    }
}
