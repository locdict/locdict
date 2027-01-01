import Foundation

// The raw values and case names in this file are what is stored on disk. Renaming one makes the
// stored value unknown, and the user's choice falls back to the default.

/// A key, or a pair of keys, that starts and stops a dictation. Only modifier keys, so the trigger
/// never types anything. Several can be active at the same time.
public enum TriggerKey: String, Sendable, Codable, CaseIterable {
    case rightOption, rightCommand, rightShift, function
    /// In pairs, the left and the right key count alike.
    case controlOption, functionControl, functionOption, functionCommand
}

/// Which microphone records.
public enum MicrophoneChoice: Sendable, Codable, Hashable {
    /// The built-in microphone if there is one, otherwise the system default.
    case preferBuiltIn
    case systemDefault
    /// One particular device, identified by the unique ID the audio system gives it.
    case device(uid: String)
}

/// The language of the app's own windows and menus.
public enum InterfaceLanguage: String, Sendable, Codable, CaseIterable {
    case system, english, german
}

/// Development builds run next to an installed release, so the two must not share a trigger key.
public enum BuildFlavor: Sendable {
    case development, release
}

/// Everything the user can set.
///
/// "Open at login" is missing on purpose: the system keeps that state, not the app.
///
/// The only ways to get a value are `defaults` and `decoded`; from there on the properties
/// themselves keep their values valid.
public struct AppSettings: Sendable, Codable, Equatable {
    // MARK: Dictation

    /// `nil`: the app chooses (the recommended model, otherwise Apple's recognizer).
    public var engine: EngineID?
    public var language: LanguageChoice
    public var microphone: MicrophoneChoice

    // MARK: Correction

    /// Apply the user's word list.
    public var useVocabulary: Bool
    public var correction: CorrectionLevel
    /// Fit capitalization and spaces to the text around the cursor.
    public var adaptToContext: Bool

    // MARK: Controls

    /// Never empty: without a trigger the app could not be used. Setting an empty set changes nothing.
    public var triggerKeys: Set<TriggerKey> {
        didSet { if triggerKeys.isEmpty { triggerKeys = oldValue } }
    }
    public var mode: TriggerMode
    public var insertion: InsertionStyle
    public var soundsEnabled: Bool
    /// 0 to 1. Values outside are limited to this range.
    public var soundVolume: Double {
        didSet { soundVolume = soundVolume.isNaN ? oldValue : min(max(soundVolume, 0), 1) }
    }
    public var muteOutputWhileDictating: Bool
    public var showStatusIndicator: Bool
    /// Size of the status indicator, 1 is the normal size. Values outside the range are limited to it.
    public var statusIndicatorScale: Double {
        didSet {
            let range = Self.statusIndicatorScaleRange
            statusIndicatorScale = statusIndicatorScale.isNaN
                ? oldValue : min(max(statusIndicatorScale, range.lowerBound), range.upperBound)
        }
    }
    public static let statusIndicatorScaleRange = 0.8...2.0
    /// Show the text in a window of its own while the user is still speaking.
    public var showsLivePreview: Bool
    /// Size of the text in that window, in points. Values outside the range are limited to it.
    public var previewTextSize: Double {
        didSet {
            let range = Self.previewTextSizeRange
            previewTextSize = previewTextSize.isNaN
                ? oldValue : min(max(previewTextSize, range.lowerBound), range.upperBound)
        }
    }
    public static let previewTextSizeRange = 12.0...28.0

    // MARK: General

    public var interfaceLanguage: InterfaceLanguage
    /// Let other programs on this Mac use the app through its local interface.
    public var agentInterfaceEnabled: Bool

    /// The settings of a new installation.
    public static func defaults(for flavor: BuildFlavor, systemLanguage: SpeechLanguage?) -> AppSettings {
        let language: LanguageChoice = switch systemLanguage {
        case .some(.german): .fixed(.german)
        case .some(.english): .fixed(.english)
        default: .automatic
        }
        return AppSettings(
            engine: nil,
            language: language,
            microphone: .preferBuiltIn,
            useVocabulary: true,
            correction: .corrected,
            adaptToContext: true,
            triggerKeys: [flavor == .development ? .rightCommand : .rightOption],
            mode: .hold,
            insertion: .typing,
            soundsEnabled: false,
            soundVolume: 0.5,
            muteOutputWhileDictating: false,
            showStatusIndicator: true,
            statusIndicatorScale: 1,
            showsLivePreview: false,
            previewTextSize: 15,
            interfaceLanguage: .system,
            agentInterfaceEnabled: false
        )
    }

    /// The part a dictation needs.
    public var dictationSettings: DictationSettings {
        DictationSettings(
            mode: mode,
            language: language,
            useVocabulary: useVocabulary,
            correction: correction,
            adaptToContext: adaptToContext,
            insertion: insertion,
            preview: showsLivePreview
        )
    }
}

// MARK: - Storage

extension AppSettings {
    /// Reads stored settings. Never fails: a field that is missing or has a value this version does not
    /// know gets its default, and all other fields keep what the user chose. Unreadable data gives the
    /// defaults.
    public static func decoded(from data: Data, flavor: BuildFlavor, systemLanguage: SpeechLanguage?) -> AppSettings {
        let defaults = defaults(for: flavor, systemLanguage: systemLanguage)
        let decoder = JSONDecoder()
        decoder.userInfo[defaultsKey] = defaults
        return (try? decoder.decode(AppSettings.self, from: data)) ?? defaults
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // The only thing JSON cannot express is a number that is not finite. `soundVolume`,
        // `statusIndicatorScale` and `previewTextSize` never are.
        return try! encoder.encode(self)
    }

    /// Use `decoded(from:flavor:systemLanguage:)` instead. Decoding directly works as well, but fills
    /// gaps with the defaults of a release build and throws when the data is not a JSON object.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ key: CodingKeys, into value: inout Value) {
            if let stored = try? container.decode(Value.self, forKey: key) { value = stored }
        }

        // Assigning to a finished value, not to `self`, makes the properties check what they are given.
        var settings = decoder.userInfo[Self.defaultsKey] as? AppSettings
            ?? .defaults(for: .release, systemLanguage: nil)
        read(.engine, into: &settings.engine)
        read(.language, into: &settings.language)
        read(.microphone, into: &settings.microphone)
        read(.useVocabulary, into: &settings.useVocabulary)
        read(.correction, into: &settings.correction)
        read(.adaptToContext, into: &settings.adaptToContext)
        if let keys = try? container.decode([Lenient<TriggerKey>].self, forKey: .triggerKeys) {
            settings.triggerKeys = Set(keys.compactMap(\.value))
        }
        read(.mode, into: &settings.mode)
        read(.insertion, into: &settings.insertion)
        read(.soundsEnabled, into: &settings.soundsEnabled)
        read(.soundVolume, into: &settings.soundVolume)
        read(.muteOutputWhileDictating, into: &settings.muteOutputWhileDictating)
        read(.showStatusIndicator, into: &settings.showStatusIndicator)
        read(.statusIndicatorScale, into: &settings.statusIndicatorScale)
        read(.showsLivePreview, into: &settings.showsLivePreview)
        read(.previewTextSize, into: &settings.previewTextSize)
        read(.interfaceLanguage, into: &settings.interfaceLanguage)
        read(.agentInterfaceEnabled, into: &settings.agentInterfaceEnabled)
        self = settings
    }

    private static let defaultsKey = CodingUserInfoKey(rawValue: "defaults")!

    /// An element of a list that may be unknown without making the whole list unreadable.
    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: any Decoder) throws {
            value = try? Value(from: decoder)
        }
    }
}
