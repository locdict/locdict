import Foundation

/// Which languages an engine can work in.
public enum LanguageSupport: Sendable, Equatable {
    /// Decided by macOS: depends on the system version and on installed language packs.
    case system
    case listed(Set<SpeechLanguage>)

    public func includes(_ language: SpeechLanguage) -> Bool {
        switch self {
        case .system: true
        case .listed(let languages): languages.contains(language)
        }
    }
}

/// One entry of the model list: what the user sees, and what the app needs to know to use it.
public struct ModelDescriptor: Sendable, Equatable, Identifiable {
    public enum Source: Sendable, Equatable {
        /// Part of macOS; nothing to download from the app.
        case system
        /// Downloaded on request. `bytes` is what the user is told before confirming.
        case download(bytes: Int64)
    }

    public var id: EngineID
    /// Product name of the model. Not translated.
    public var name: String
    public var source: Source
    public var languages: LanguageSupport
    /// The model can be told which language to expect. Without it the model decides itself.
    public var acceptsLanguageHint: Bool
    /// The model is offered only on Macs with at least this much memory …
    public var minimumMemoryGB: Int
    /// … and at least this Apple silicon generation (the number in "M4"). `nil`: any.
    public var minimumChipGeneration: Int?
    /// Marked in the list as using noticeably more energy.
    public var highEnergy: Bool
    public var profile: EngineProfile

    public var downloadBytes: Int64? {
        if case .download(let bytes) = source { bytes } else { nil }
    }
}

/// What the catalog needs to know about the Mac it runs on.
public struct Machine: Sendable, Equatable {
    public var memoryGB: Int
    /// The number in "M4". `nil` when it could not be determined.
    public var chipGeneration: Int?

    public init(memoryGB: Int, chipGeneration: Int?) {
        self.memoryGB = memoryGB
        self.chipGeneration = chipGeneration
    }

    /// Reads the generation out of a processor name such as "Apple M4 Pro".
    public static func chipGeneration(fromProcessorName name: String) -> Int? {
        guard let range = name.range(of: #"\bM(\d+)\b"#, options: .regularExpression) else { return nil }
        return Int(name[range].dropFirst())
    }
}

/// The models the app knows. One flat list; a model that does not fit this Mac is left out,
/// not greyed out.
public struct ModelCatalog: Sendable, Equatable {
    public var models: [ModelDescriptor]
    /// The additional model suggested to new users.
    public var recommended: EngineID

    public init(models: [ModelDescriptor], recommended: EngineID) {
        self.models = models
        self.recommended = recommended
    }

    public func descriptor(for id: EngineID) -> ModelDescriptor? {
        models.first { $0.id == id }
    }

    /// The models offered on this Mac, in list order.
    public func offered(on machine: Machine) -> [ModelDescriptor] {
        models.filter { fits($0, machine) }
    }

    /// The recommended model if it is offered on this Mac.
    public func recommendation(on machine: Machine) -> ModelDescriptor? {
        offered(on: machine).first { $0.id == recommended }
    }

    private func fits(_ model: ModelDescriptor, _ machine: Machine) -> Bool {
        guard machine.memoryGB >= model.minimumMemoryGB else { return false }
        guard let required = model.minimumChipGeneration else { return true }
        // A chip that cannot be identified is treated as too old for the demanding models.
        guard let generation = machine.chipGeneration else { return false }
        return generation >= required
    }
}

extension EngineID {
    public static let apple = EngineID(rawValue: "apple")
    public static let cohereNano = EngineID(rawValue: "cohere-nano")
    public static let parakeetUltra = EngineID(rawValue: "parakeet-ultra")
    public static let cohereLarge = EngineID(rawValue: "cohere-large")
}

extension ModelCatalog {
    private static let cohereLanguages: Set<SpeechLanguage> = languages(
        "en fr de es it pt nl pl el ar ja zh vi ko")
    private static let parakeetLanguages: Set<SpeechLanguage> = languages(
        "bg hr cs da nl en et fi fr de el hu it lv lt mt pl pt ro sk sl es sv ru uk")

    private static func languages(_ codes: String) -> Set<SpeechLanguage> {
        Set(codes.split(separator: " ").map { SpeechLanguage(rawValue: String($0)) })
    }

    /// The models of version 1.0. Sizes are those of the pinned model revisions.
    ///
    /// Models above 1 GB are offered from 16 GB of memory and M4 on. That line is changed only
    /// after a measurement on the Mac type in question; the app does not measure itself.
    public static let standard = ModelCatalog(
        models: [
            ModelDescriptor(
                id: .apple, name: "Apple", source: .system, languages: .system,
                acceptsLanguageHint: true, minimumMemoryGB: 0, minimumChipGeneration: nil,
                highEnergy: false,
                profile: EngineProfile(id: .apple, padding: 0.5)),
            ModelDescriptor(
                id: .cohereNano, name: "Cohere Transcribe 2.0 Nano", source: .download(bytes: 509_944_000),
                languages: .listed(cohereLanguages), acceptsLanguageHint: true,
                minimumMemoryGB: 0, minimumChipGeneration: nil,
                highEnergy: false,
                profile: EngineProfile(id: .cohereNano, tailRecording: 0.3, maximumPause: 2)),
            ModelDescriptor(
                id: .parakeetUltra, name: "Parakeet Ultra", source: .download(bytes: 632_314_500),
                languages: .listed(parakeetLanguages), acceptsLanguageHint: false,
                minimumMemoryGB: 0, minimumChipGeneration: nil,
                highEnergy: false,
                profile: EngineProfile(id: .parakeetUltra, tailRecording: 0.3, maximumPause: 2)),
            ModelDescriptor(
                id: .cohereLarge, name: "Cohere Transcribe 2.0", source: .download(bytes: 4_341_802_089),
                languages: .listed(cohereLanguages), acceptsLanguageHint: true,
                minimumMemoryGB: 16, minimumChipGeneration: 4,
                highEnergy: true,
                profile: EngineProfile(id: .cohereLarge, tailRecording: 0.3, recognitionLimit: 60, maximumPause: 2)),
        ],
        recommended: .cohereNano)
}
