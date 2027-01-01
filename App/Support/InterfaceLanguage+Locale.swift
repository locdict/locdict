import Foundation
import LocDictCore
import SwiftUI

extension InterfaceLanguage {
    /// The locale that makes the windows appear in this language. Region settings such as the
    /// date format stay those of the Mac.
    var locale: Locale {
        let code: Locale.LanguageCode
        switch self {
        case .system: return .current
        case .english: code = .english
        case .german: code = .german
        }
        var components = Locale.Components(locale: .current)
        components.languageComponents = Locale.Language.Components(languageCode: code)
        return Locale(components: components)
    }

    /// For texts outside of SwiftUI: window titles, menus.
    func string(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }
}

extension View {
    /// Shows this view in the language the user chose for the app. For the root view of a window;
    /// a change takes effect at once.
    func interfaceLanguage(of model: AppModel) -> some View {
        modifier(InterfaceLanguageModifier(model: model))
    }
}

private struct InterfaceLanguageModifier: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content.environment(\.locale, model.settings.interfaceLanguage.locale)
    }
}
