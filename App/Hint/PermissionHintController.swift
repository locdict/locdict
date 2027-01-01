import AppKit
import LocDictCore
import LocDictDesktop
import Observation
import SwiftUI

/// Shows a small window when a dictation went to the clipboard because the permission to insert
/// text is missing. Keep one for the life of the app.
///
/// The window never takes the keyboard focus: the user presses ⌘V, and the text has to land in the
/// app they were writing in.
@MainActor
final class PermissionHintController {
    /// Distance to the edges of the screen.
    private static let margin: CGFloat = 24

    private let model: AppModel
    /// The setup explains the same thing. While it is on screen, this window stays away.
    private let isSetupVisible: () -> Bool
    /// By itself the window comes once per start of the app, at most.
    private var wasShown = false
    private var panel: NSPanel?
    private var notices: Task<Void, Never>?
    private var permissionUpdates: Task<Void, Never>?

    init(model: AppModel, isSetupVisible: @escaping () -> Bool) {
        self.model = model
        self.isSetupVisible = isSetupVisible
        notices = Task { [weak self, model] in
            for await shown in Observations({ model.notice }) {
                self?.noticeChanged(to: shown?.notice)
            }
        }
    }

    isolated deinit {
        notices?.cancel()
        permissionUpdates?.cancel()
    }

    private func noticeChanged(to notice: Notice?) {
        guard notice == .textOnClipboard(.permissionMissing),
              !wasShown, !isSetupVisible() else { return }
        wasShown = true
        show()
    }

    private func show() {
        let view = PermissionHintView(
            continueWithPaste: { [weak self] in self?.close() },
            openSettings: { [model] in model.openInsertionSettings(.current) })
        let contents = FirstClickHostingView(rootView: view.interfaceLanguage(of: model))
        let panel = FocuslessPanel(
            contentRect: NSRect(origin: .zero, size: contents.fittingSize),
            styleMask: Self.styleMask, backing: .buffered, defer: false)
        Self.style(panel, language: model.settings.interfaceLanguage)
        panel.contentView = contents
        panel.setContentSize(contents.fittingSize)
        panel.level = .floating
        // On every desktop, and above apps in full screen.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        self.panel = panel

        // Top right on the screen with the pointer: there it covers neither the place where the
        // user writes nor the status indicator.
        if let area = NSScreen.withPointer?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: area.maxX - panel.frame.width - Self.margin,
                y: area.maxY - panel.frame.height - Self.margin))
        }
        // In front of the other windows, but neither active nor key.
        panel.orderFrontRegardless()
        closeWhenGranted()
    }

    /// Given to the panel when it is made: added later, `.nonactivatingPanel` has no effect, and
    /// a click on the panel would activate this app.
    static let styleMask: NSWindow.StyleMask = [.titled, .nonactivatingPanel]

    static func style(_ window: NSWindow, language: InterfaceLanguage) {
        window.title = language.string("\(Bundle.main.appName) – Permission Missing")
        window.isMovableByWindowBackground = true
    }

    /// The user gives the permission in System Settings, and the system does not report that.
    /// A permission for some apps only does not count: the app at hand is not one of them.
    private func closeWhenGranted() {
        permissionUpdates = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                model.rereadPermissions()
                if model.permissions.insertion == .granted { return close() }
            }
        }
    }

    private func close() {
        permissionUpdates?.cancel()
        permissionUpdates = nil
        panel?.close()
        panel = nil
    }
}

struct PermissionHintView: View {
    var list = InsertionList.current
    var continueWithPaste: () -> Void = {}
    var openSettings: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                // By name first: an app that was not opened through the Finder has only a placeholder as its icon.
                Image(nsImage: NSImage(named: "AppIcon") ?? NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(Bundle.main.appName) can’t insert text yet")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Your dictation is on the clipboard. Paste it with **⌘V** (Command + V).")
                }
            }
            Divider()
            Text("To let \(Bundle.main.appName) insert text by itself:")
                .fontWeight(.semibold)
            InsertionInstructions(list: list, startsWithButton: true)
            Text(list.explanation)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Continue with ⌘V", action: continueWithPaste)
                    .buttonStyle(.bordered)
                Button("Open System Settings", action: openSettings)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 470)
        // The window is never active. Its buttons should not look switched off because of that.
        .environment(\.appearsActive, true)
    }
}

// MARK: - The way through System Settings

/// The list in System Settings that decides about inserting text. The setup and the hint both
/// lead there.
enum InsertionList {
    /// Up to macOS 27.2: a switch for every app.
    case accessibility
    /// Since macOS 27.3: more steps, with warnings.
    case protectionOverride

    static var current: InsertionList {
        if #available(macOS 27.3, *) { .protectionOverride } else { .accessibility }
    }

    /// As System Settings shows it.
    var name: LocalizedStringKey {
        switch self {
        case .accessibility: "Accessibility"
        case .protectionOverride: "System & App Protection Override"
        }
    }

    /// What the permission is used for, and what to expect on the way.
    var explanation: LocalizedStringKey {
        switch self {
        case .accessibility:
            "\(Bundle.main.appName) uses this to read the text field at your cursor and to insert your dictation there, nothing more."
        case .protectionOverride:
            "macOS shows red warnings about everything this would allow. \(Bundle.main.appName) uses it to read the text field at your cursor and to insert your dictation there, nothing more."
        }
    }

    /// Bold is what the user reads on the screen.
    fileprivate var steps: [LocalizedStringKey] {
        switch self {
        case .accessibility:
            ["Turn on **\(Bundle.main.appName)** in the list. If it is missing, add it with **+**."]
        case .protectionOverride:
            [
                "Click **+** below the list and choose **\(Bundle.main.appName)**.",
                "Choose **Override System Protections** (not “Choose Apps”) and confirm each item with **OK**.",
            ]
        }
    }
}

/// The numbered steps to the permission.
struct InsertionInstructions: View {
    let list: InsertionList
    /// Whether the list starts with the click on the button below it.
    let startsWithButton: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(steps.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    if steps.count > 1 {
                        Text("\(index + 1).")
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(steps[index])
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var steps: [LocalizedStringKey] {
        (startsWithButton ? ["Click **Open System Settings** below."] : []) + list.steps
    }
}

extension AppModel {
    /// Opens the list. Since macOS 27.3 the system asks nothing itself; the request only makes it
    /// offer this app among the recently requested ones.
    func openInsertionSettings(_ list: InsertionList) {
        if list == .protectionOverride { actions.askForPermission(.insertion) }
        actions.openSystemSettings(.insertion)
    }
}
