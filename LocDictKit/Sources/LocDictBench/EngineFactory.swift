import LocDictCore
import LocDictEngines

/// The one place where the measuring tool gets its engines from.
///
/// With `split`, long recordings are recognized the way the app does it: cut at pauses into
/// sections, each prepared as the model's profile asks for and recognized on its own. Without it
/// the engine gets every recording in one piece, exactly as it was recorded.
func makeEngine(id: EngineID, store: ModelStore, split: Bool = false) -> (any SpeechEngine)? {
    guard let engine = try? Engines.make(id, store: store) else { return nil }
    return split ? SectionedEngine(engine: engine) : engine
}

/// How the app prepares the audio for this model.
func profile(for id: EngineID) -> EngineProfile {
    ModelCatalog.standard.descriptor(for: id)?.profile ?? EngineProfile(id: id, longAudio: .split)
}

/// Runs an engine through the app's own recognizer, without a substitute engine. The profile is the
/// one from the model catalog; with any other one, the audio would not be prepared as in the app.
struct SectionedEngine: SpeechEngine {
    let engine: any SpeechEngine
    var id: EngineID { engine.id }

    func readiness(for language: LanguageChoice) async -> EngineReadiness { await engine.readiness(for: language) }
    func load() async throws { try await engine.load() }
    func unload() async { await engine.unload() }

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        let candidate = EngineCandidate(engine: engine, profile: profile(for: engine.id))
        switch await Recognizer().recognize(clip, options: options, with: candidate, other: { nil }) {
        case .text(let recognized): return Transcript(text: recognized.text, duration: clip.duration)
        case .noText: return Transcript()
        case .failed: throw EngineError.recognitionFailed(reason: "sectioned recognition failed")
        }
    }
}
