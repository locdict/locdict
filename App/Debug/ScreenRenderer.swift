#if DEBUG
import AppKit
import LocDictCore

/// Draws the windows listed in `Screens.swift` into PNG files, for looking at them without using
/// the app:
///
///     LocDictNext --render-screens <folder>
///
/// Nothing appears on screen, no service is started, and no settings, permissions or devices are
/// read. The windows show sample data only.
@MainActor
enum ScreenRenderer {
    private static let option = "--render-screens"

    /// Does not return when the option was given.
    static func runIfRequested() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: option) else { return }
        guard arguments.indices.contains(index + 1) else {
            print("Usage: \(option) <folder>")
            exit(2)
        }
        let folder = URL(filePath: arguments[index + 1], directoryHint: .isDirectory)

        // No Dock icon, no menu bar, never active.
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for screen in Screen.all {
                for language in Language.allCases {
                    for appearance in Appearance.allCases {
                        let file = folder.appending(path: "\(screen.name).\(language.rawValue)\(appearance.suffix).png")
                        try picture(of: screen, language: language, appearance: appearance).write(to: file)
                        print(file.lastPathComponent)
                    }
                }
            }
        } catch {
            print("Rendering failed: \(error)")
            exit(1)
        }
        exit(0)
    }

    private enum Language: String, CaseIterable {
        case english = "en"
        case german = "de"

        var setting: InterfaceLanguage { self == .german ? .german : .english }
    }

    private enum Appearance: CaseIterable {
        case light, dark

        var suffix: String { self == .dark ? ".dark" : "" }
        var name: NSAppearance.Name { self == .dark ? .darkAqua : .aqua }
    }

    private struct NoPicture: Error {}

    private static func picture(of screen: Screen, language: Language, appearance: Appearance) throws -> Data {
        let model = AppModel.sample()
        model.change {
            $0.interfaceLanguage = language.setting
            // The sample dictates in the language of its picture.
            $0.language = .fixed(language == .german ? .german : .english)
        }

        let window = OffscreenWindow(contentViewController: screen.content(model))
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.appearance = NSAppearance(named: appearance.name)
        screen.prepare(window)

        // SwiftUI finishes layout, and the window takes its final size, over several passes.
        for _ in 0..<10 {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }

        // The frame view contains the title bar as well.
        guard let view = window.contentView?.superview else { throw NoPicture() }
        view.display()
        let scale = 2
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width) * scale,
            pixelsHigh: Int(view.bounds.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw NoPicture() }
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw NoPicture() }
        return png
    }
}

/// A window that is never shown but draws its controls as if it were in front.
private final class OffscreenWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }

    // What AppKit asks before it draws a control or the title bar in color. Not public, which is
    // fine here: this file is not part of a release build.
    @objc(hasKeyAppearance) var hasKeyAppearance: Bool { true }
    @objc(hasMainAppearance) var hasMainAppearance: Bool { true }
    @objc(_hasActiveAppearance) var hasActiveAppearance: Bool { true }
    @objc(_hasActiveControls) var hasActiveControls: Bool { true }
}
#endif
