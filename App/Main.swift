import AppKit

@main
@MainActor
enum Main {
    static func main() {
        #if DEBUG
        // Before anything else: this mode must not start any part of the app.
        ScreenRenderer.runIfRequested()
        #endif

        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        // Menu bar app: no Dock icon, no main window.
        application.setActivationPolicy(.accessory)
        application.run()
    }
}
