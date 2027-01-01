import FluidAudio
import Foundation
import LocDictCore

/// Parakeet Ultra, run with Core ML. The model decides the language itself; a fixed language is
/// only checked against the list of languages it knows.
public struct ParakeetEngine: SpeechEngine {
    public let id = EngineID.parakeetUltra
    let host: ModelHost<AsrManager>

    /// - Parameter manifest: The files of the model. Leave out to use the list shipped with the app.
    public init(store: ModelStore, manifest: ModelManifest? = nil) throws {
        FluidAudioSetup.apply()
        host = ModelHost(
            store: store,
            manifest: try .resolve(manifest, for: .parakeetUltra),
            languages: ModelCatalog.languages(of: .parakeetUltra),
            loader: { folder in
                // Only `loadLocal` takes exactly this folder. The library's other ways of loading
                // look in a folder of their own naming and may delete and download files.
                let models = try AsrModels.loadLocal(from: folder, version: .ultra)
                let manager = AsrManager(config: .default)
                try await manager.loadModels(models)
                return manager
            },
            recognizer: { manager, samples, _ in
                // New for every dictation, so that nothing carries over from the one before.
                var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                return try await manager.transcribe(samples, decoderState: &state).text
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
}
