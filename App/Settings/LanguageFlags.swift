import LocDictCore
import SwiftUI

/// Two flags at the top right of the settings window: the interface language with one click, from
/// every area. The flag of the language on screen is shown in full, the other one faded.
struct LanguageFlags: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            // Each language in its own words, so it can always be found.
            flag("🇩🇪", name: "Deutsch", language: .german)
            flag("🇬🇧", name: "English", language: .english)
        }
        .padding(.trailing, 14)
    }

    private func flag(_ symbol: String, name: String, language: InterfaceLanguage) -> some View {
        // Asked of the same locale that puts the windows into their language, so the two cannot
        // disagree. With "System" that is the language macOS picks for the app.
        let onScreen = model.settings.interfaceLanguage.locale.language.languageCode
            == language.locale.language.languageCode
        return Button {
            model.change { $0.interfaceLanguage = language }
        } label: {
            Text(verbatim: symbol)
                .font(.title2)
                .opacity(onScreen ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: name))
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityAddTraits(onScreen ? .isSelected : [])
    }
}
