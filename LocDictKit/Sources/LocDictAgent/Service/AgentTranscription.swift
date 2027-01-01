import Dispatch
import Foundation
import LocDictCore

/// Ends a transcription with a reason the program is told.
struct AgentRefusal: Error {
    let code: AgentErrorCode

    init(_ code: AgentErrorCode) {
        self.code = code
    }
}

/// Transcribes one audio file for a program, section by section.
///
/// Only the audio of the current section and a little beyond it is in memory. Cancelling the
/// task ends `run` promptly while it waits for a dictation, a load or a recognition. The one
/// exception is the question whether the engine is ready: engines have to answer it at once
/// (see `SpeechEngine.readiness`), so it has no time limit of its own.
struct AgentTranscription: Sendable {
    let host: any AgentHost
    let recognizer: Recognizer
    let limits: AgentLimits
    /// Already taken for this transcription.
    let slot: TranscriptionSlot

    /// - Parameters:
    ///   - begin: Called once, when file, language and model are fine.
    ///   - deliver: Called for every section with text and for every gap, in order.
    func run(
        _ descriptor: OwnedDescriptor,
        language code: String?,
        begin: @Sendable () async throws -> Void,
        deliver: @Sendable (AgentText) async throws -> Void
    ) async throws -> AgentSummary {
        let audio = AudioPieces()
        try await reading { [limits] in try await audio.open(descriptor, limits: limits) }
        let language = try await language(for: code)
        var engine = try await engine(for: language)
        engine.engine = SlotHoldingEngine(base: engine.engine, slot: slot)
        try Task.checkCancellation()
        try await begin()

        var splitter = recognizer.splitter
        splitter.maximumLength = min(splitter.maximumLength, engine.profile.singleShotLimit)
        // With the shortest allowed rest beyond the limit, the splitter may cut anywhere up to it.
        let wanted = AudioClip.sampleCount(for: splitter.maximumLength + splitter.minimumRest)

        var buffer: [Float] = []
        // Of everything read so far. A section that holds nothing but room noise is told by it.
        var loudest: Float = 0
        var atEnd = false
        var position = 0
        var delivered = 0
        var gaps = 0
        var standing = Recognizer.Standing()

        while true {
            while !atEnd, buffer.count < wanted {
                let missing = wanted - buffer.count
                let piece = try await reading { try await audio.next(maximumSamples: missing) }
                buffer += piece?.samples ?? []
                loudest = max(loudest, piece?.peak ?? 0)
                atEnd = (piece?.samples.count ?? 0) < missing
            }
            // The rest stays in the buffer: with more audio behind it, it may be cut elsewhere.
            guard let range = splitter.sections(of: AudioClip(samples: buffer)).first else { break }
            let section = AudioClip(samples: Array(buffer[range]))
            buffer.removeFirst(range.count)
            let start = Double(position) / AudioClip.sampleRate
            position += range.count
            let end = Double(position) / AudioClip.sampleRate

            // A dictation never waits longer than one section.
            try await abandoningOnCancel { [host] in await host.waitWhileDictating() }
            try Task.checkCancellation()
            let recognized = try await text(
                of: section, loudest: loudest, isFirst: start == 0, language: language, engine: engine,
                standing: &standing)
            guard let text = recognized else { continue }
            try await deliver(AgentText(index: delivered, start: start, end: end, text: text.words, gap: text.isGap))
            delivered += 1
            if text.isGap { gaps += 1 }
        }
        return AgentSummary(
            sections: delivered, gaps: gaps, audioSeconds: Double(position) / AudioClip.sampleRate,
            engine: engine.id.rawValue)
    }

    /// `nil` for silence, and for a file too short to contain a word.
    private func text(
        of section: AudioClip, loudest: Float, isFirst: Bool, language: LanguageChoice, engine: EngineCandidate,
        standing: inout Recognizer.Standing
    ) async throws -> (words: String, isGap: Bool)? {
        guard section.duration >= engine.profile.minimumDuration else { return nil }
        // Only the model selected in the app, never another one.
        let outcome = await recognizer.recognize(
            section, loudest: loudest, options: TranscriptionOptions(language: language), with: engine,
            other: { nil })
        switch outcome {
        case .text(let recognized):
            var transcript = Transcript(text: recognized.text, duration: section.duration)
            // As in a long dictation: a cut in a running sentence may leave punctuation behind.
            if !isFirst { Recognizer.dropLeadingPunctuation(&transcript) }
            return (transcript.text, recognized.hasGaps)
        case .noText:
            return nil
        case .failed(.cancelled):
            throw CancellationError()
        case .failed(let failure):
            // The rule of long dictations: a model that is stuck is not asked for every section.
            standing.note(failure)
            guard standing.usable else { throw AgentRefusal(.recognitionFailed) }
            return (Transcript.gapMarker, true)
        }
    }

    // MARK: - Before it starts

    private func language(for code: String?) async throws -> LanguageChoice {
        guard let code = code?.lowercased() else { return await host.language() }
        if code == "auto" { return .automatic }
        // Nothing but a language code gets as far as an engine.
        guard (2...3).contains(code.count), code.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            throw AgentRefusal(.languageUnsupported)
        }
        return .fixed(SpeechLanguage(rawValue: code))
    }

    private func engine(for language: LanguageChoice) async throws -> EngineCandidate {
        guard let candidate = await host.engine(for: language)?.candidate else { throw AgentRefusal(.noEngine) }
        switch await candidate.engine.readiness(for: language) {
        case .ready, .installed: return candidate
        case .languageUnsupported: throw AgentRefusal(.languageUnsupported)
        case .notInstalled, .unavailable: throw AgentRefusal(.noEngine)
        }
    }

    // MARK: - Reading

    private func reading<Result: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        do {
            return try await abandoningOnCancel { [slot] in try await slot.holding(operation) }
        } catch let error as AudioReaderError {
            throw AgentRefusal(Self.code(for: error))
        }
    }

    private static func code(for error: AudioReaderError) -> AgentErrorCode {
        switch error {
        case .notARegularFile, .notReadable: .fileNotReadable
        case .fileTooLarge: .fileTooLarge
        case .tooLong: .audioTooLong
        case .emptyFile, .unsupportedFormat, .readFailed: .audioUnsupported
        }
    }
}

/// The selected engine; keeps the place for transcriptions taken while a recognition is under
/// way, also when nobody waits for its result any more.
private struct SlotHoldingEngine: SpeechEngine {
    let base: any SpeechEngine
    let slot: TranscriptionSlot

    var id: EngineID { base.id }
    func readiness(for language: LanguageChoice) async -> EngineReadiness { await base.readiness(for: language) }
    func load() async throws { try await base.load() }
    func unload() async { await base.unload() }

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        try await slot.holding { try await base.transcribe(clip, options: options) }
    }
}

/// Reads the file on a queue of its own: reading blocks, and on a network volume possibly for long.
private actor AudioPieces {
    private let queue = DispatchSerialQueue(label: "agent-audio")
    private var reader: DescriptorAudioReader?

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func open(_ descriptor: OwnedDescriptor, limits: AgentLimits) throws {
        reader = try DescriptorAudioReader(
            descriptor: descriptor, maximumBytes: limits.maximumFileBytes,
            maximumDuration: limits.maximumAudioSeconds)
    }

    func next(maximumSamples: Int) throws -> AudioClip? {
        try reader?.next(maximumSamples: maximumSamples)
    }
}

/// Runs `operation`, but stops waiting for it as soon as the current task is cancelled, even if
/// the operation itself does not react to that.
private func abandoningOnCancel<Result: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Result
) async throws -> Result {
    let (results, continuation) = AsyncThrowingStream<Result, any Error>.makeStream()
    let work = Task {
        do {
            continuation.yield(try await operation())
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
    defer { work.cancel() }
    for try await result in results { return result }
    throw CancellationError()
}
