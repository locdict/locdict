import AppKit
import LocDictCore
import Observation
import SwiftUI

/// The window about the app. Keep one for the life of the app and call `show()`.
@MainActor
final class AboutWindowController: NSWindowController {
    private var languageUpdates: Task<Void, Never>?

    init(model: AppModel) {
        let window = NSWindow(contentViewController: Self.content(model))
        Self.style(window, language: model.settings.interfaceLanguage)
        super.init(window: window)
        window.center()
        languageUpdates = Task { [weak window, model] in
            for await language in Observations({ model.settings.interfaceLanguage }) {
                window?.title = Self.title(in: language)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    isolated deinit {
        languageUpdates?.cancel()
    }

    /// Brings the window to the front. A menu bar app has to activate itself for that.
    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    static func content(_ model: AppModel, page: AboutPage = .privacy) -> NSViewController {
        let controller = NSHostingController(rootView: AboutView(page: page).interfaceLanguage(of: model))
        controller.sizingOptions = .preferredContentSize
        return controller
    }

    static func style(_ window: NSWindow, language: InterfaceLanguage) {
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.title = title(in: language)
    }

    private static func title(in language: InterfaceLanguage) -> String {
        language.string("About \(Bundle.main.appName)")
    }
}
