import Foundation
import LocDictCore

/// One recording of a measurement.
public struct BenchItem: Sendable {
    public var name: String
    /// What is said in the recording. Empty for silence and noise.
    public var reference: String
    /// Called right before the recording is needed, so that a long list does not have to fit into memory.
    public var audio: @Sendable () throws -> AudioClip

    public init(name: String, reference: String, audio: @escaping @Sendable () throws -> AudioClip) {
        self.name = name
        self.reference = reference
        self.audio = audio
    }
}

public enum BenchListError: Error, Equatable, Sendable {
    case empty
    case duplicateName(String)
}

/// The list of recordings: one per line, the name without extension, white space, the spoken text.
/// A line with only a name stands for a recording without speech.
public enum BenchList {
    public struct Entry: Sendable, Equatable {
        public var name: String
        public var reference: String

        public init(name: String, reference: String) {
            self.name = name
            self.reference = reference
        }
    }

    public static func parse(_ text: String) throws -> [Entry] {
        var names: Set<String> = []
        var entries: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let name = parts.first.map(String.init) else { continue }
            guard names.insert(name).inserted else { throw BenchListError.duplicateName(name) }
            let reference = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            entries.append(Entry(name: name, reference: reference))
        }
        guard !entries.isEmpty else { throw BenchListError.empty }
        return entries
    }
}

/// What the engine made of one recording.
public struct BenchPiece: Codable, Sendable, Equatable {
    public var name: String
    public var reference: String
    public var text: String
    /// Length of the recording, without padding.
    public var audioSeconds: Double
    public var recognitionSeconds: Double
    /// Set when the engine reported an error; `text` is empty then.
    public var failure: String?

    public init(
        name: String, reference: String, text: String, audioSeconds: Double, recognitionSeconds: Double,
        failure: String? = nil
    ) {
        self.name = name
        self.reference = reference
        self.text = text
        self.audioSeconds = audioSeconds
        self.recognitionSeconds = recognitionSeconds
        self.failure = failure
    }
}

/// A complete run of one model, as stored in the result file.
public struct BenchReport: Codable, Sendable, Equatable {
    public var engine: String
    /// The fixed revision of the model files, if known.
    public var modelRevision: String?
    /// Language code, or "auto".
    public var language: String
    /// Seconds of silence added before and after every recording.
    public var padding: Double
    public var loadSeconds: Double
    public var pieces: [BenchPiece]

    public init(
        engine: String, modelRevision: String? = nil, language: String, padding: Double, loadSeconds: Double,
        pieces: [BenchPiece]
    ) {
        self.engine = engine
        self.modelRevision = modelRevision
        self.language = language
        self.padding = padding
        self.loadSeconds = loadSeconds
        self.pieces = pieces
    }

    public init(contentsOf url: URL) throws {
        self = try JSONDecoder().decode(BenchReport.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Speed of one model on one recording.
public struct LatencyReport: Codable, Sendable, Equatable {
    public var audioSeconds: Double
    /// The very first load after installation or a system update takes much longer, because the
    /// system prepares the model for this Mac. Measure twice to see the everyday value.
    public var loadSeconds: Double
    public var firstSeconds: Double
    /// The recognitions after the first one.
    public var warmSeconds: [Double]

    public var medianWarmSeconds: Double? { Statistics.median(warmSeconds) }
}

/// Sends recordings through one engine and takes the times.
public struct BenchRunner: Sendable {
    public let engine: any SpeechEngine
    public let language: LanguageChoice
    public let padding: TimeInterval

    public init(engine: any SpeechEngine, language: LanguageChoice, padding: TimeInterval = 0) {
        self.engine = engine
        self.language = language
        self.padding = padding
    }

    /// An error on a single recording is noted in the report and the run goes on. An engine that
    /// cannot be loaded, an unreadable recording and cancellation end the run.
    public func run(
        _ items: [BenchItem], modelRevision: String? = nil, progress: (_ finished: Int) -> Void = { _ in }
    ) async throws -> BenchReport {
        let loadSeconds = try await seconds { try await engine.load() }
        var pieces: [BenchPiece] = []
        for item in items {
            try Task.checkCancellation()
            let clip = try item.audio()
            let input = clip.padded(leading: padding, trailing: padding)
            var text = ""
            var failure: String?
            let duration = try await seconds {
                do {
                    text = try await transcribe(input)
                } catch let error where !(error is CancellationError) && error as? EngineError != .cancelled {
                    failure = String(describing: error)
                }
            }
            pieces.append(
                BenchPiece(
                    name: item.name, reference: item.reference, text: text, audioSeconds: clip.duration,
                    recognitionSeconds: duration, failure: failure))
            progress(pieces.count)
        }
        return BenchReport(
            engine: engine.id.rawValue, modelRevision: modelRevision, language: Self.code(for: language),
            padding: padding, loadSeconds: loadSeconds, pieces: pieces)
    }

    /// Loads the engine, recognizes `clip` once cold and then `warmRuns` times.
    public func measureLatency(of clip: AudioClip, warmRuns: Int) async throws -> LatencyReport {
        let input = clip.padded(leading: padding, trailing: padding)
        let loadSeconds = try await seconds { try await engine.load() }
        let firstSeconds = try await seconds { _ = try await transcribe(input) }
        var warmSeconds: [Double] = []
        for _ in 0..<warmRuns {
            warmSeconds.append(try await seconds { _ = try await transcribe(input) })
        }
        return LatencyReport(
            audioSeconds: clip.duration, loadSeconds: loadSeconds, firstSeconds: firstSeconds, warmSeconds: warmSeconds)
    }

    private func transcribe(_ clip: AudioClip) async throws -> String {
        try await engine.transcribe(clip, options: TranscriptionOptions(language: language)).text
    }

    private func seconds(_ work: () async throws -> Void) async rethrows -> Double {
        let start = ContinuousClock.now
        try await work()
        return (ContinuousClock.now - start) / .seconds(1)
    }

    private static func code(for language: LanguageChoice) -> String {
        switch language {
        case .automatic: "auto"
        case .fixed(let language): language.rawValue
        }
    }
}
