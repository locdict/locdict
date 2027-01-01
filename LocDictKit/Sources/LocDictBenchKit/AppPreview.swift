import Foundation
import LocDictCore
import Synchronization

/// Runs the live preview of the app itself, `LivePreview`, on growing recordings. The measurement
/// of `PreviewRunner` recognizes everything from the start in every step; this one shows what the
/// app really displays, and how often the model is asked for it.
///
/// Every step sees the recording up to its own length, however long the step before it took.
public struct AppPreviewRunner: Sendable {
    public let engine: any SpeechEngine
    /// How the app prepares the audio for this model.
    public let profile: EngineProfile
    public let language: LanguageChoice
    public let step: TimeInterval
    /// Longer recordings are cut off here. `nil`: use them whole.
    public let maximumSeconds: TimeInterval?

    public init(
        engine: any SpeechEngine, profile: EngineProfile, language: LanguageChoice, step: TimeInterval = 1,
        maximumSeconds: TimeInterval? = nil
    ) {
        self.engine = engine
        self.profile = profile
        self.language = language
        self.step = step
        self.maximumSeconds = maximumSeconds
    }

    public func run(
        _ items: [BenchItem], modelRevision: String? = nil, progress: (_ finished: Int) -> Void = { _ in }
    ) async throws -> PreviewReport {
        try await engine.load()
        // The preview uses a model only if it is ready, and says nothing if it is not.
        guard await engine.readiness(for: language) == .ready else {
            throw EngineError.loadFailed(reason: "not ready after loading")
        }
        let options = TranscriptionOptions(language: language)
        // The first recognition after loading is slower and would distort the times.
        _ = try await engine.transcribe(.silence(seconds: 1), options: options)

        let watched = WatchedEngine(engine)
        let candidate = EngineCandidate(engine: watched, profile: profile)
        let recognizer = Recognizer()
        var pieces: [PreviewPiece] = []
        for item in items {
            var clip = try item.audio()
            if let maximumSeconds { clip = clip.slice(from: 0, to: maximumSeconds) }
            var preview = LivePreview()
            var states: [PreviewState] = []
            for length in PreviewRunner.lengths(duration: clip.duration, step: step) {
                try Task.checkCancellation()
                let recorded = clip.slice(from: 0, to: length)
                let start = ContinuousClock.now
                let pass = await preview.pass(
                    audio: { AudioClip(samples: Array(recorded.samples.dropFirst($0))) },
                    engine: candidate, options: options, recognizer: recognizer)
                states.append(PreviewState(
                    audioSeconds: recorded.duration, recognitionSeconds: (ContinuousClock.now - start) / .seconds(1),
                    // Without a new text, the one before stays on display.
                    text: pass.text ?? states.last?.text ?? "", failure: watched.takeFailure(),
                    askedEngine: pass.askedEngine, isAtRest: pass.isAtRest, isNewText: pass.text != nil))
            }

            try Task.checkCancellation()
            let start = ContinuousClock.now
            let outcome = await recognizer.recognize(clip, options: options, with: candidate, other: { nil })
            var final = PreviewState(
                audioSeconds: clip.duration, recognitionSeconds: (ContinuousClock.now - start) / .seconds(1), text: "",
                failure: watched.takeFailure())
            switch outcome {
            case .text(let recognized): final.text = recognized.text
            case .noText: break
            case .failed(let failure): final.failure = final.failure ?? String(describing: failure)
            }
            pieces.append(PreviewPiece(name: item.name, states: states, final: final))
            progress(pieces.count)
        }
        return PreviewReport(engine: engine.id.rawValue, modelRevision: modelRevision, step: step, pieces: pieces)
    }
}

/// Remembers the errors of an engine. The preview keeps them to itself, because the app has
/// nothing to say about them; a measurement must not miss them.
private final class WatchedEngine: SpeechEngine {
    private let engine: any SpeechEngine
    private let failure = Mutex<String?>(nil)

    init(_ engine: any SpeechEngine) { self.engine = engine }

    var id: EngineID { engine.id }
    func readiness(for language: LanguageChoice) async -> EngineReadiness { await engine.readiness(for: language) }
    func load() async throws { try await engine.load() }
    func unload() async { await engine.unload() }

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        do {
            return try await engine.transcribe(clip, options: options)
        } catch {
            failure.withLock { $0 = String(describing: error) }
            throw error
        }
    }

    /// The latest error since the last call.
    func takeFailure() -> String? {
        failure.withLock { failure in
            defer { failure = nil }
            return failure
        }
    }
}

/// The figures of one recording measured with the preview of the app.
public struct AppPreviewFigures: Sendable, Equatable {
    public var steps: Int
    /// Steps in which the model was asked.
    public var asked: Int
    /// Steps in which the preview reported that the speaker is pausing. Only the first step after
    /// speech does; the ones after it have nothing to report until speech goes on.
    public var atRest: Int
    /// Computing time of the steps in which the model was asked.
    public var medianSeconds: Double?
    public var longestSeconds: Double?
    /// Words on display after the last step.
    public var lastWords: Int
    public var finalWords: Int

    /// `nil` when the recording was not measured with the preview of the app.
    public init?(_ piece: PreviewPiece) {
        guard piece.states.allSatisfy({ $0.askedEngine != nil }) else { return nil }
        let times = piece.states.filter { $0.askedEngine == true }.map(\.recognitionSeconds)
        steps = piece.states.count
        asked = times.count
        atRest = piece.states.count { $0.isAtRest == true }
        medianSeconds = Statistics.median(times)
        longestSeconds = times.max()
        lastWords = TextNormalizer.words(in: piece.states.last?.text ?? "").count
        finalWords = TextNormalizer.words(in: piece.final.text).count
    }
}
