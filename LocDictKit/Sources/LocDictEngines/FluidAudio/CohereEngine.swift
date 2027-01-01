import FluidAudio
import Foundation
import LocDictCore

/// The two Cohere Transcribe models, run with Core ML.
public struct CohereEngine: SpeechEngine {
    public enum Model: Sendable, CaseIterable {
        case nano
        case large

        public var id: EngineID {
            switch self {
            case .nano: .cohereNano
            case .large: .cohereLarge
            }
        }

        fileprivate var checkpoint: CohereAsrConfig.Model {
            switch self {
            case .nano: .transcribe2Nano
            case .large: .transcribe2
            }
        }

        /// Always named: without it the library silently falls back to older files.
        fileprivate var decoder: CoherePipeline.DecoderVariant {
            switch self {
            case .nano: .v5Int8
            case .large: .v5
            }
        }
    }

    struct Loaded: Sendable {
        let pipeline: CoherePipeline
        let models: CoherePipeline.LoadedModels
    }

    /// The text without filler words and repeated starts ("uh", "I, I mean"), as one would write
    /// it down. The other choice of the model writes every sound.
    static let transcriptMode = CohereAsrConfig.TranscriptMode.clean

    public let id: EngineID
    let host: ModelHost<Loaded>

    /// - Parameter manifest: The files of the model. Leave out to use the list shipped with the app.
    public init(_ model: Model, store: ModelStore, manifest: ModelManifest? = nil) throws {
        FluidAudioSetup.apply()
        id = model.id
        host = ModelHost(
            store: store,
            manifest: try .resolve(manifest, for: model.id),
            languages: ModelCatalog.languages(of: model.id),
            loader: { folder in
                let models = try await CoherePipeline.loadModels(
                    encoderDir: folder, decoderDir: folder, vocabDir: folder,
                    model: model.checkpoint, decoderVariant: model.decoder, wordTimestamps: false)
                return Loaded(pipeline: CoherePipeline(), models: models)
            },
            recognizer: { loaded, samples, language in
                let result = try await loaded.pipeline.transcribeLong(
                    audio: samples, models: loaded.models,
                    // Always passed: leaving it out means English, `nil` means "detect".
                    language: try language.map(Self.libraryLanguage),
                    transcriptMode: Self.transcriptMode)
                // The model stopped at its length limit and dropped the rest of a window.
                guard result.cappedWindows == 0 else {
                    throw EngineError.recognitionFailed(reason: "the text is incomplete")
                }
                return result.text
            })
    }

    public func readiness(for language: LanguageChoice) async -> EngineReadiness {
        await host.readiness(for: language)
    }

    public func load() async throws { try await host.load() }

    public func unload() async { await host.unload() }

    public func retire() async { await host.retire() }

    public func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        try await host.transcribe(clip, language: options.language)
    }

    static func libraryLanguage(_ language: SpeechLanguage) throws -> CohereAsrConfig.Language {
        guard let known = CohereAsrConfig.Language(rawValue: language.rawValue) else {
            throw EngineError.languageUnsupported
        }
        return known
    }
}
