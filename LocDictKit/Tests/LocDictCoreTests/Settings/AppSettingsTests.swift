import Foundation
import Testing
@testable import LocDictCore

@Suite struct AppSettingsTests {
    let defaults = AppSettings.defaults(for: .release, systemLanguage: .german)

    /// Every field differs from the defaults.
    var customized: AppSettings {
        var settings = defaults
        settings.engine = EngineID(rawValue: "some-engine")
        settings.language = .fixed(SpeechLanguage(rawValue: "fr"))
        settings.microphone = .device(uid: "USB-1")
        settings.useVocabulary = false
        settings.correction = .tidy
        settings.adaptToContext = false
        settings.triggerKeys = [.function, .controlOption]
        settings.mode = .toggle
        settings.insertion = .paste
        settings.soundsEnabled = true
        settings.soundVolume = 0.25
        settings.muteOutputWhileDictating = true
        settings.showStatusIndicator = false
        settings.statusIndicatorScale = 1.5
        settings.showsLivePreview = true
        settings.previewTextSize = 20
        settings.interfaceLanguage = .english
        settings.agentInterfaceEnabled = true
        return settings
    }

    /// Decodes with defaults that differ from those of `init(from:)`, so a mix-up is noticed.
    private func decoded(_ data: Data) -> AppSettings {
        .decoded(from: data, flavor: .release, systemLanguage: .german)
    }

    private func decoded(_ json: String) -> AppSettings {
        decoded(Data(json.utf8))
    }

    /// The stored form of `customized` after a change to its fields.
    private func stored(_ change: (inout [String: Any]) -> Void) throws -> Data {
        var fields = try #require(try JSONSerialization.jsonObject(with: customized.encoded()) as? [String: Any])
        change(&fields)
        return try JSONSerialization.data(withJSONObject: fields)
    }

    // MARK: - Defaults

    @Test func defaultsOfARelease() {
        #expect(defaults.engine == nil)
        #expect(defaults.microphone == .preferBuiltIn)
        #expect(defaults.useVocabulary)
        #expect(defaults.correction == .corrected)
        #expect(defaults.adaptToContext)
        #expect(defaults.triggerKeys == [.rightOption])
        #expect(defaults.mode == .hold)
        #expect(defaults.insertion == .typing)
        #expect(!defaults.soundsEnabled)
        #expect(defaults.soundVolume == 0.5)
        #expect(!defaults.muteOutputWhileDictating)
        #expect(defaults.showStatusIndicator)
        #expect(defaults.statusIndicatorScale == 1)
        #expect(defaults.previewTextSize == 15)
        #expect(defaults.interfaceLanguage == .system)
        #expect(!defaults.agentInterfaceEnabled)
    }

    @Test func aDevelopmentBuildDiffersOnlyInTheTriggerKey() {
        var development = AppSettings.defaults(for: .development, systemLanguage: .german)
        #expect(development.triggerKeys == [.rightCommand])
        development.triggerKeys = [.rightOption]
        #expect(development == defaults)
    }

    @Test(arguments: [
        (SpeechLanguage.german, LanguageChoice.fixed(.german)),
        (.english, .fixed(.english)),
        (SpeechLanguage(rawValue: "fr"), .automatic),
        (nil, .automatic),
    ] as [(SpeechLanguage?, LanguageChoice)])
    func languageFollowsTheSystemWhenItIsGermanOrEnglish(system: SpeechLanguage?, expected: LanguageChoice) {
        #expect(AppSettings.defaults(for: .release, systemLanguage: system).language == expected)
    }

    // MARK: - Setting values

    @Test func theLastTriggerKeyCannotBeRemoved() {
        var settings = customized
        settings.triggerKeys.remove(.function)
        settings.triggerKeys.remove(.controlOption)
        #expect(settings.triggerKeys == [.controlOption])
        settings.triggerKeys = []
        #expect(settings.triggerKeys == [.controlOption])
    }

    @Test(arguments: [(7, 1), (-0.1, 0), (0.3, 0.3), (.infinity, 1), (-.infinity, 0), (.nan, 0.5)] as [(Double, Double)])
    func volumeStaysInRange(set: Double, expected: Double) {
        var settings = defaults
        settings.soundVolume = set
        #expect(settings.soundVolume == expected)
        #expect(decoded(settings.encoded()) == settings)
    }

    @Test(arguments: [(7, 2), (0.1, 0.8), (1.3, 1.3), (.infinity, 2), (-.infinity, 0.8), (.nan, 1)] as [(Double, Double)])
    func indicatorScaleStaysInRange(set: Double, expected: Double) {
        var settings = defaults
        settings.statusIndicatorScale = set
        #expect(settings.statusIndicatorScale == expected)
        #expect(decoded(settings.encoded()) == settings)
    }

    @Test(arguments: [(70, 28), (3, 12), (18.5, 18.5), (.infinity, 28), (-.infinity, 12), (.nan, 15)] as [(Double, Double)])
    func previewTextSizeStaysInRange(set: Double, expected: Double) {
        var settings = defaults
        settings.previewTextSize = set
        #expect(settings.previewTextSize == expected)
        #expect(decoded(settings.encoded()) == settings)
    }

    // MARK: - Storage

    @Test func storedSettingsComeBackUnchanged() {
        #expect(decoded(defaults.encoded()) == defaults)
        #expect(decoded(customized.encoded()) == customized)
    }

    @Test(arguments: [MicrophoneChoice.preferBuiltIn, .systemDefault, .device(uid: "Ä \"1\"")])
    func everyMicrophoneChoiceComesBack(choice: MicrophoneChoice) {
        var settings = customized
        settings.microphone = choice
        #expect(decoded(settings.encoded()).microphone == choice)
    }

    /// Pins the stored form: when this test fails, existing installations lose settings.
    @Test func theStoredFormStaysReadable() {
        let json = """
            {"engine": "some-engine", "language": {"fixed": {"_0": "fr"}}, "microphone": {"device": {"uid": "USB-1"}},
             "useVocabulary": false, "correction": "tidy", "adaptToContext": false,
             "triggerKeys": ["function", "controlOption"], "mode": "toggle", "insertion": "paste",
             "soundsEnabled": true, "soundVolume": 0.25, "muteOutputWhileDictating": true,
             "showStatusIndicator": false, "statusIndicatorScale": 1.5, "showsLivePreview": true,
             "previewTextSize": 20, "interfaceLanguage": "english", "agentInterfaceEnabled": true}
            """
        #expect(decoded(json) == customized)
    }

    static let fields: [(name: String, reset: @Sendable (inout AppSettings, AppSettings) -> Void)] = [
        ("engine", { $0.engine = $1.engine }),
        ("language", { $0.language = $1.language }),
        ("microphone", { $0.microphone = $1.microphone }),
        ("useVocabulary", { $0.useVocabulary = $1.useVocabulary }),
        ("correction", { $0.correction = $1.correction }),
        ("adaptToContext", { $0.adaptToContext = $1.adaptToContext }),
        ("triggerKeys", { $0.triggerKeys = $1.triggerKeys }),
        ("mode", { $0.mode = $1.mode }),
        ("insertion", { $0.insertion = $1.insertion }),
        ("soundsEnabled", { $0.soundsEnabled = $1.soundsEnabled }),
        ("soundVolume", { $0.soundVolume = $1.soundVolume }),
        ("muteOutputWhileDictating", { $0.muteOutputWhileDictating = $1.muteOutputWhileDictating }),
        ("showStatusIndicator", { $0.showStatusIndicator = $1.showStatusIndicator }),
        ("statusIndicatorScale", { $0.statusIndicatorScale = $1.statusIndicatorScale }),
        ("showsLivePreview", { $0.showsLivePreview = $1.showsLivePreview }),
        ("previewTextSize", { $0.previewTextSize = $1.previewTextSize }),
        ("interfaceLanguage", { $0.interfaceLanguage = $1.interfaceLanguage }),
        ("agentInterfaceEnabled", { $0.agentInterfaceEnabled = $1.agentInterfaceEnabled }),
    ]

    @Test func theFieldListOfTheseTestsIsComplete() throws {
        let stored = try #require(try JSONSerialization.jsonObject(with: customized.encoded()) as? [String: Any])
        #expect(Set(stored.keys) == Set(Self.fields.map(\.name)))
    }

    @Test(arguments: Self.fields.indices)
    func aMissingOrInvalidFieldGetsItsDefaultAndTheOthersStay(index: Int) throws {
        let field = Self.fields[index]
        var expected = customized
        field.reset(&expected, defaults)

        #expect(decoded(try stored { $0[field.name] = nil }) == expected, "missing")
        #expect(decoded(try stored { $0[field.name] = NSNull() }) == expected, "null")
        #expect(decoded(try stored { $0[field.name] = ["fromTheFuture": ["x": 1]] }) == expected, "other type")
    }

    @Test(arguments: ["correction", "mode", "insertion", "interfaceLanguage"])
    func anUnknownChoiceGetsTheDefault(name: String) throws {
        let field = try #require(Self.fields.first { $0.name == name })
        var expected = customized
        field.reset(&expected, defaults)
        #expect(decoded(try stored { $0[name] = "fromTheFuture" }) == expected)
    }

    @Test func additionalFieldsDoNotMatter() throws {
        #expect(decoded(try stored { $0["fromTheFuture"] = [1, 2] }) == customized)
    }

    @Test func unknownTriggerKeysAreDropped() throws {
        let data = try stored { $0["triggerKeys"] = ["leftPedal", "rightShift", 5, NSNull()] as [Any] }
        #expect(decoded(data).triggerKeys == [.rightShift])
    }

    @Test(arguments: [[], ["leftPedal"]])
    func withoutAnyKnownTriggerKeyTheDefaultApplies(names: [String]) throws {
        let data = try stored { $0["triggerKeys"] = names }
        #expect(decoded(data).triggerKeys == [.rightOption])
        #expect(AppSettings.decoded(from: data, flavor: .development, systemLanguage: nil).triggerKeys == [.rightCommand])
    }

    @Test(arguments: [(7, 1), (-3, 0)] as [(Double, Double)])
    func aStoredVolumeIsLimited(stored volume: Double, expected: Double) throws {
        #expect(decoded(try stored { $0["soundVolume"] = volume }).soundVolume == expected)
    }

    @Test(arguments: [(7, 2), (-3, 0.8)] as [(Double, Double)])
    func aStoredIndicatorScaleIsLimited(stored scale: Double, expected: Double) throws {
        #expect(decoded(try stored { $0["statusIndicatorScale"] = scale }).statusIndicatorScale == expected)
    }

    @Test(arguments: [(70, 28), (-3, 12)] as [(Double, Double)])
    func aStoredPreviewTextSizeIsLimited(stored size: Double, expected: Double) throws {
        #expect(decoded(try stored { $0["previewTextSize"] = size }).previewTextSize == expected)
    }

    @Test(arguments: ["", "{", "not json", "[]", "null", "5", "{}"])
    func unreadableDataGivesTheDefaults(json: String) {
        #expect(decoded(json) == defaults)
    }

    @Test func truncatedOrBinaryDataGivesTheDefaults() {
        #expect(decoded(customized.encoded().dropLast(5)) == defaults)
        #expect(decoded(Data([0xFF, 0x00, 0xFE])) == defaults)
    }

    @Test func plainDecodingFillsGapsWithReleaseDefaults() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"mode": "toggle"}"#.utf8))
        var expected = AppSettings.defaults(for: .release, systemLanguage: nil)
        expected.mode = .toggle
        #expect(settings == expected)
    }

    // MARK: - Use

    @Test func aDictationGetsItsPartOfTheSettings() {
        #expect(customized.dictationSettings == DictationSettings(
            mode: .toggle, language: .fixed(SpeechLanguage(rawValue: "fr")), useVocabulary: false,
            correction: .tidy, adaptToContext: false, insertion: .paste, preview: true
        ))
        #expect(defaults.dictationSettings == DictationSettings(language: .fixed(.german)))
    }

    @Test func theInMemoryStoreReturnsWhatWasSaved() async {
        let store: any SettingsStore = InMemorySettingsStore(defaults)
        #expect(await store.load() == defaults)
        await store.save(customized)
        #expect(await store.load() == customized)
    }
}
