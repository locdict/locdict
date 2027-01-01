import AppKit
import LocDictCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let services = AppServices()
    private lazy var settingsWindow = SettingsWindowController(model: services.model)
    private lazy var setupWindow = SetupWindowController(model: services.model)
    private lazy var aboutWindow = AboutWindowController(model: services.model)
    private var statusPanel: StatusPanelController?
    private var previewPanel: PreviewPanelController?
    private var permissionHint: PermissionHintController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        // The items say themselves whether they can be chosen (see `menuNeedsUpdate`).
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        NSApplication.shared.mainMenu = Self.makeMainMenu()
        showInMenuBar(nil)
        // Before the services start: loading the model is the first thing to be seen.
        statusPanel = StatusPanelController(model: services.model) { [weak self] in self?.showInMenuBar($0) }
        previewPanel = PreviewPanelController(model: services.model)
        permissionHint = PermissionHintController(model: services.model) { [weak self] in
            self?.setupWindow.isVisible ?? false
        }
        Task {
            await services.start()
            // The delegate lives as long as the app.
            services.model.actions.showSettings = { self.settingsWindow.show() }
            services.model.actions.showSetup = { self.setupWindow.show() }
            services.model.actions.showSampleStatus = { self.statusPanel?.showSample() }
            if !services.model.setupFinished { setupWindow.show() }
        }
    }

    /// The app was opened once more, in the Finder for example. It has no Dock icon and may be
    /// overlooked in the menu bar, so a window shows that it is running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if services.model.setupFinished { showSettings() } else { showSetup() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Write what is unsaved, let a dictation put its text in place and close the interface
        // for agents before the process ends. But never let that keep the app, a logout or a
        // shutdown from ending: after a few seconds it ends in any case.
        let limit: Duration = services.hasTextUnderWay ? .seconds(10) : .seconds(3)
        Task {
            await services.stop()
            replyToTermination(sender)
        }
        Task {
            try? await Task.sleep(for: limit)
            replyToTermination(sender)
        }
        return .terminateLater
    }

    private var hasRepliedToTermination = false

    private func replyToTermination(_ application: NSApplication) {
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        application.reply(toApplicationShouldTerminate: true)
    }

    // MARK: - Menu bar

    private func showInMenuBar(_ line: StatusLine?) {
        statusItem?.button?.image = NSImage(
            systemSymbolName: line?.symbol ?? StatusLine.readySymbol,
            accessibilityDescription: [appName, line?.summary].compactMap(\.self).joined(separator: ", "))
    }

    // MARK: - Menu

    /// Built every time it opens, so it follows the language of the interface.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let language = services.model.settings.interfaceLanguage
        menu.removeAllItems()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let title = NSMenuItem(title: "\(appName) \(version)", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        if let line = services.model.statusLine {
            let status = NSMenuItem(title: line.summary, action: nil, keyEquivalent: "")
            status.subtitle = line.detail
            status.image = NSImage(systemSymbolName: line.symbol, accessibilityDescription: nil)
            status.isEnabled = false
            menu.addItem(status)
        }
        if !services.model.setupFinished {
            let setup = NSMenuItem(
                title: language.string("Continue Setup…"), action: #selector(showSetup), keyEquivalent: "")
            setup.target = self
            menu.addItem(setup)
        }
        menu.addItem(.separator())
        // The safety net: whatever became of the latest dictation, its text can be had again.
        let copyLast = NSMenuItem(
            title: language.string("Copy Last Dictation"), action: #selector(copyLastDictation), keyEquivalent: "")
        copyLast.target = self
        copyLast.isEnabled = services.model.hasLastDictation
        menu.addItem(copyLast)
        menu.addItem(.separator())
        let settings = NSMenuItem(
            title: language.string("Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let about = NSMenuItem(
            title: language.string("About \(appName)"), action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        if ProjectLinks.releases != nil {
            let releases = NSMenuItem(
                title: language.string("Check for a New Version…"), action: #selector(openReleases), keyEquivalent: "")
            releases.target = self
            menu.addItem(releases)
        }
        menu.addItem(.separator())
        menu.addItem(
            withTitle: language.string("Quit"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
    }

    @objc private func copyLastDictation() {
        services.model.actions.copyLastDictation()
    }

    @objc private func showSettings() {
        settingsWindow.show()
    }

    @objc private func showSetup() {
        setupWindow.show()
    }

    @objc private func showAbout() {
        aboutWindow.show()
    }

    /// Opens the page in the browser. The app itself does not look for new versions.
    @objc private func openReleases() {
        if let releases = ProjectLinks.releases { NSWorkspace.shared.open(releases) }
    }

    private var appName: String { Bundle.main.appName }

    /// Never visible, as this app has no menu bar of its own. But ⌘V and the other shortcuts work
    /// in its text fields only if a menu contains them.
    private static func makeMainMenu() -> NSMenu {
        let edit = NSMenu()
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        return main
    }
}
