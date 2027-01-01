import LocDictCore
import SwiftUI

/// The language to dictate in, as far as the model in use lets one choose. Shown in the settings
/// and in the last step of the setup: a wrong language is the likeliest reason for a poor first
/// dictation.
struct LanguagePicker: View {
    let model: AppModel
    /// The line below the label that says what the model does with the language. The setup leaves
    /// it out: its window has a fixed height.
    var showsNote = true

    @Environment(\.locale) private var locale

    var body: some View {
        Picker(selection: model.binding(\.language)) {
            // Apple's recognition does not detect the language: it takes the one of the Mac.
            Text(model.modelInUse == .apple ? "Automatic (language of the Mac)" : "Automatic")
                .tag(LanguageChoice.automatic)
            Divider()
            ForEach(languages, id: \.self) { language in
                Text(verbatim: name(of: language)).tag(LanguageChoice.fixed(language))
            }
        } label: {
            Text("Language")
            if showsNote, let note { Text(note) }
        }
        .disabled(!acceptsLanguage && !chosenIsUnknown)
    }

    private var descriptor: ModelDescriptor? {
        model.models.first { $0.id == model.modelInUse }?.descriptor
    }

    private var acceptsLanguage: Bool { descriptor?.acceptsLanguageHint ?? true }

    /// A fixed language the model does not know stops every dictation. It has to stay changeable,
    /// also with a model that otherwise finds the language itself.
    private var chosenIsUnknown: Bool {
        guard case .fixed(let chosen) = model.settings.language,
              case .listed(let languages) = descriptor?.languages else { return false }
        return !languages.contains(chosen)
    }

    private var note: LocalizedStringKey? {
        acceptsLanguage ? nil : "This model detects the language itself."
    }

    /// The languages of the model, sorted by name, and in any case the chosen one.
    private var languages: [SpeechLanguage] {
        var offered: Set<SpeechLanguage> = switch descriptor?.languages {
        case .listed(let languages): languages
        // macOS decides; these are the ones Apple's recognizer knows on every supported system.
        case .system, nil: Set(["de", "en", "es", "fr", "it", "ja", "ko", "pt", "zh"].map(SpeechLanguage.init))
        }
        if case .fixed(let chosen) = model.settings.language { offered.insert(chosen) }
        return offered.sorted { name(of: $0).compare(name(of: $1), locale: locale) == .orderedAscending }
    }

    private func name(of language: SpeechLanguage) -> String {
        let name = locale.localizedString(forIdentifier: language.rawValue) ?? language.rawValue
        return name.prefix(1).uppercased(with: locale) + name.dropFirst()
    }
}
