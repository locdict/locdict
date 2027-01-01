import AppKit
import Observation
import SwiftUI

/// The areas of the settings, in the order of the toolbar.
enum SettingsPage: String, CaseIterable {
    case dictation, correction, controls, general

    var title: LocalizedStringResource {
        switch self {
        case .dictation: "Dictation"
        case .correction: "Correction"
        case .controls: "Controls"
        case .general: "General"
        }
    }

    var symbol: String {
        switch self {
        case .dictation: "mic"
        case .correction: "textformat"
        case .controls: "keyboard"
        case .general: "gearshape"
        }
    }

    @MainActor @ViewBuilder
    func view(_ model: AppModel) -> some View {
        switch self {
        case .dictation: DictationSettingsView(model: model)
        case .correction: CorrectionSettingsView(model: model)
        case .controls: ControlsSettingsView(model: model)
        case .general: GeneralSettingsView(model: model)
        }
    }
}

/// The settings window. Keep one for the life of the app and call `show()`.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentViewController: SettingsTabViewController(model: model))
        Self.style(window, model: model)
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Brings the window to the front. A menu bar app has to activate itself for that.
    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// The look of a macOS settings window: areas in the toolbar, neither resizable nor minimizable.
    /// At the top right, the flags for the interface language.
    static func style(_ window: NSWindow, model: AppModel) {
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false

        let flags = NSHostingView(rootView: LanguageFlags(model: model))
        flags.frame.size = flags.fittingSize
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .trailing
        accessory.view = flags
        window.addTitlebarAccessoryViewController(accessory)
    }

    // The user may come back from System Settings.
    func windowDidBecomeKey(_ notification: Notification) {
        model.actions.refreshPermissions()
    }

    // The window is kept, so its views do not disappear: an old result would still be there next
    // time, and the sample of the preview would stay on screen.
    func windowWillClose(_ notification: Notification) {
        model.vocabularyChange = nil
        model.showsPreviewSample = false
    }
}

/// The toolbar with the areas. SwiftUI offers this look only for apps built on its own `App` type;
/// this is the system's own controller for it.
@MainActor
final class SettingsTabViewController: NSTabViewController {
    private let model: AppModel
    private let pages = SettingsPage.allCases
    private var languageUpdates: Task<Void, Never>?

    init(model: AppModel, page: SettingsPage = .dictation) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        for page in pages {
            let controller = NSHostingController(rootView: page.view(model).interfaceLanguage(of: model))
            controller.sizingOptions = .preferredContentSize
            let item = NSTabViewItem(viewController: controller)
            item.identifier = page.rawValue
            item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil)
            addTabViewItem(item)
        }
        selectedTabViewItemIndex = pages.firstIndex(of: page) ?? 0
        updateTitles()
        languageUpdates = Task { [weak self, model] in
            for await _ in Observations({ model.settings.interfaceLanguage }) {
                self?.updateTitles()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    isolated deinit {
        languageUpdates?.cancel()
    }

    /// The window shows the title of the selected area.
    private func updateTitles() {
        for (page, item) in zip(pages, tabViewItems) {
            let title = model.settings.interfaceLanguage.string(page.title)
            item.label = title
            item.viewController?.title = title
        }
        // The tab controller sets the window title only when the user switches areas.
        if tabViewItems.indices.contains(selectedTabViewItemIndex) {
            viewIfLoaded?.window?.title = tabViewItems[selectedTabViewItemIndex].label
        }
    }
}
