import AppKit
import LocDictDesktop
import SwiftUI

/// The window of the first setup. Keep one for the life of the app and call `show()`.
///
/// Closing the window in the last step finishes the setup, just as "Finish" does. Closing it
/// earlier means "later": it comes back at the next start of the app, and until then the menu
/// offers to continue.
@MainActor
final class SetupWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?
    /// The step the window shows.
    private var step = SetupStep.microphone
    private var permissionUpdates: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// Brings the window to the front, at the step where the user left it.
    func show() {
        let window = window ?? makeWindow()
        self.window = window
        // A menu bar app has to activate itself for that.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        followPermissions()
    }

    static func style(_ window: NSWindow) {
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
    }

    private func makeWindow() -> NSWindow {
        step = .microphone
        let view = SetupView(
            model: model, step: step,
            stepChanged: { [weak self] in self?.step = $0 },
            finish: { [weak self] in self?.finish() })
        let controller = NSHostingController(rootView: view.interfaceLanguage(of: model))
        controller.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: controller)
        Self.style(window)
        window.title = Bundle.main.appName
        window.delegate = self
        window.center()
        return window
    }

    private func finish() {
        guard let window else { return }
        // The next time, the setup starts at its first step.
        self.window = nil
        model.actions.finishSetup()
        window.close()
        // The button that was clicked belongs to the window: keep it until the click is over.
        Task { withExtendedLifetime(window) {} }
    }

    /// Asked for the close button and ⌘W, but not when `finish` closes the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard step == .testDictation else { return true }
        finish()
        return false
    }

    /// The user gives the permissions in System Settings, and the system does not report that.
    private func followPermissions() {
        guard permissionUpdates == nil else { return }
        permissionUpdates = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let before = model.permissions
                model.rereadPermissions()
                // System Settings covers this window, and there is no Dock icon to get back to it.
                let isNew = [Permission.microphone, .insertion].contains {
                    !before[$0].isGiven && model.permissions[$0].isGiven
                }
                if isNew { window?.orderFrontRegardless() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        permissionUpdates?.cancel()
        permissionUpdates = nil
    }
}

extension AppModel {
    /// Reads the permissions again, and nothing else: `actions.refreshPermissions` also asks the
    /// audio system for its devices, which is too much for every second. Never shows a dialog.
    func rereadPermissions() {
        let now = PermissionStatus.current()
        if now != permissions { permissions = now }
    }
}

extension Bundle {
    /// The name of the app as the Finder and System Settings show it.
    var appName: String {
        object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ProcessInfo.processInfo.processName
    }
}
