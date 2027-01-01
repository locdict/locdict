import Foundation

/// Keeps the settings between launches.
///
/// Implementations store `AppSettings.encoded()` as one document and read it with
/// `AppSettings.decoded(from:flavor:systemLanguage:)`, which copes with every older or newer version.
public protocol SettingsStore: Sendable {
    /// The stored settings, or the defaults when nothing usable is stored.
    func load() async -> AppSettings
    func save(_ settings: AppSettings) async
}

/// Keeps the settings only as long as it exists. For tests and previews.
public actor InMemorySettingsStore: SettingsStore {
    private var settings: AppSettings

    public init(_ settings: AppSettings) {
        self.settings = settings
    }

    public func load() -> AppSettings {
        settings
    }

    public func save(_ settings: AppSettings) {
        self.settings = settings
    }
}
