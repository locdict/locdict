import AppKit
import LocDictCore
import SwiftUI

/// The texts of the window, in the order of the switch.
enum AboutPage: String, CaseIterable {
    case privacy, license, notices

    var title: LocalizedStringKey {
        switch self {
        case .privacy: "Privacy"
        case .license: "License"
        case .notices: "Third-Party Notices"
        }
    }
}

/// What this app is, what it does with the user's data, and the licenses.
struct AboutView: View {
    @State private var page: AboutPage

    init(page: AboutPage = .privacy) {
        _page = State(initialValue: page)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(20)
            Picker("Text shown", selection: $page) {
                ForEach(AboutPage.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.bottom, 12)
            Divider()
            ScrollView {
                text
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .background(.background)
            // A new text starts at its top.
            .id(page)
        }
        // Wide enough for the lines of the license, also with scroll bars that are always shown.
        .frame(width: 540, height: 640)
    }

    private var header: some View {
        HStack(spacing: 16) {
            // By name first: the system knows the icon of an app only once it has registered it.
            Image(nsImage: NSImage(named: "AppIcon") ?? NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: Bundle.main.appName)
                    .font(.title2.bold())
                Text("Version \(Self.information("CFBundleShortVersionString")) (\(Self.information("CFBundleVersion")))")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("Dictation that stays on this Mac.")
                #if DEBUG || DEVLOG
                Text("This is a development version.")
                    .foregroundStyle(.secondary)
                #endif
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var text: some View {
        switch page {
        case .privacy: PrivacyText()
        case .license: LegalText(resource: "License")
        case .notices: LegalText(resource: "ThirdPartyNotices")
        }
    }

    private static func information(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }
}

/// What the app does with the user's data. Every sentence describes what the code does: whoever
/// changes the code in one of these points changes the sentence as well.
private struct PrivacyText: View {
    /// The folder of the app, without the name of the user.
    private let folder = (AppPaths().root.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Your voice and your text") {
                Text("Recording and speech recognition happen on this Mac only. The app sends neither your voice nor your text over the internet.")
                Text("Recordings are not saved.")
                #if !(DEBUG || DEVLOG)
                Text("Dictated text is not saved either. Only the latest text stays in memory until the app quits, so that you can copy it again.")
                #endif
                Text("The app types your dictation into the app you are working in. If you choose “Clipboard (⌘V)” in the settings instead, it puts the text on the clipboard for a moment and then puts back what was there before. If the text cannot be inserted, for example because the permission is missing, the app puts it on the clipboard, where it stays until something else is copied.")
            }
            #if DEBUG || DEVLOG
            section("Only in this development version") {
                Text("This version saves the text of every dictation in the files texts.txt and texts.previous.txt, to check the correction. They are in the app’s folder and stay on this Mac.")
                Text("It also keeps a log of events without any text (times, durations, model, errors) in the files log.txt and log.previous.txt in the same folder.")
            }
            #endif
            section("Internet") {
                Text("The app connects to the internet for one purpose only: to download a speech model from huggingface.co. It does so when you ask for it, or when the model you use is missing. As with every download, the provider sees your IP address.")
                Text("The language pack for Apple’s speech recognition is downloaded by macOS.")
                Text("There is no account and no advertising, and the app sends nothing about how you use it.")
            }
            section("What is saved on this Mac") {
                Text("Your settings, your word list, the downloaded models, and the accesses you create for other programs are in this folder:")
                Text(verbatim: folder)
                Text("In addition, macOS keeps prepared copies of the downloaded models in its cache for this app. They can take several gigabytes.")
            }
            section("Other programs") {
                Text("The interface for other programs is off until you turn it on in the settings. It works only on this Mac and only with an access key.")
                Text("A program that has an audio file transcribed receives the text. What happens to it there is up to that program.")
            }
        }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .bold()
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A text that ships with the app as a file. It is shown as it is, never translated.
private struct LegalText: View {
    let resource: String

    var body: some View {
        // The text has fixed line breaks; this size keeps its lines whole.
        Text(verbatim: contents)
            .font(.system(size: 10, design: .monospaced))
    }

    private var contents: String {
        guard let file = Bundle.main.url(forResource: resource, withExtension: "txt"),
              let text = try? String(contentsOf: file, encoding: .utf8)
        else {
            assertionFailure("\(resource).txt is missing in the app")
            return ""
        }
        return text
    }
}
