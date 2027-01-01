import Foundation
import LocDictCore

// Measures a live preview that recognizes the recording so far again and again while the person
// is speaking: how much of the shown text survives, and how much computing it takes.

/// The text recognized from the first `audioSeconds` of a recording.
public struct PreviewState: Codable, Sendable, Equatable {
    public var audioSeconds: Double
    public var recognitionSeconds: Double
    public var text: String
    /// Set when the engine reported an error; `text` is empty then.
    public var failure: String?

    // Known only when the preview of the app was measured (`AppPreviewRunner`). `text` is what is
    // on display after the step then, also when the step brought nothing new or failed.

    /// Whether the model was asked at all.
    public var askedEngine: Bool?
    /// The preview reported that the speaker is pausing.
    public var isAtRest: Bool?
    /// Whether the step reported a text. Otherwise `text` is still the one from before.
    public var isNewText: Bool?

    public init(
        audioSeconds: Double, recognitionSeconds: Double, text: String, failure: String? = nil,
        askedEngine: Bool? = nil, isAtRest: Bool? = nil, isNewText: Bool? = nil
    ) {
        self.audioSeconds = audioSeconds
        self.recognitionSeconds = recognitionSeconds
        self.text = text
        self.failure = failure
        self.askedEngine = askedEngine
        self.isAtRest = isAtRest
        self.isNewText = isNewText
    }
}

public struct PreviewPiece: Codable, Sendable, Equatable {
    public var name: String
    /// What the preview would have shown, in order of growing length.
    public var states: [PreviewState]
    /// The text of the whole recording.
    public var final: PreviewState

    public init(name: String, states: [PreviewState], final: PreviewState) {
        self.name = name
        self.states = states
        self.final = final
    }
}

/// A complete preview run of one model, as stored in the result file.
public struct PreviewReport: Codable, Sendable, Equatable {
    public var engine: String
    public var modelRevision: String?
    /// Seconds of new audio between two recognitions.
    public var step: Double
    public var pieces: [PreviewPiece]

    public init(engine: String, modelRevision: String? = nil, step: Double, pieces: [PreviewPiece]) {
        self.engine = engine
        self.modelRevision = modelRevision
        self.step = step
        self.pieces = pieces
    }

    public init(contentsOf url: URL) throws {
        self = try JSONDecoder().decode(PreviewReport.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Recognizes growing beginnings of recordings.
public struct PreviewRunner: Sendable {
    public let engine: any SpeechEngine
    public let language: LanguageChoice
    public let step: TimeInterval
    /// Longer recordings are cut off here. `nil`: use them whole.
    public let maximumSeconds: TimeInterval?

    public init(
        engine: any SpeechEngine, language: LanguageChoice, step: TimeInterval = 1, maximumSeconds: TimeInterval? = nil
    ) {
        self.engine = engine
        self.language = language
        self.step = step
        self.maximumSeconds = maximumSeconds
    }

    /// The lengths at which the preview is refreshed. The full length is not among them.
    static func lengths(duration: TimeInterval, step: TimeInterval) -> [TimeInterval] {
        // Less than a tenth of a second before the end there is nothing new to show.
        (1...).lazy.map { Double($0) * step }.prefix { $0 <= duration - 0.1 }.map { $0 }
    }

    public func run(
        _ items: [BenchItem], modelRevision: String? = nil, progress: (_ finished: Int) -> Void = { _ in }
    ) async throws -> PreviewReport {
        try await engine.load()
        // The first recognition after loading is slower and would distort the times. A tone, not
        // silence: recognized the way the app does it, silence never reaches the model.
        let tone = AudioClip(samples: (0..<AudioClip.sampleCount(for: 1)).map { 0.1 * sin(Float($0) * 0.17) })
        _ = try await recognize(tone)
        var pieces: [PreviewPiece] = []
        for item in items {
            var clip = try item.audio()
            if let maximumSeconds { clip = clip.slice(from: 0, to: maximumSeconds) }
            var states: [PreviewState] = []
            for length in Self.lengths(duration: clip.duration, step: step) {
                states.append(try await recognize(clip.slice(from: 0, to: length)))
            }
            pieces.append(PreviewPiece(name: item.name, states: states, final: try await recognize(clip)))
            progress(pieces.count)
        }
        return PreviewReport(engine: engine.id.rawValue, modelRevision: modelRevision, step: step, pieces: pieces)
    }

    private func recognize(_ clip: AudioClip) async throws -> PreviewState {
        try Task.checkCancellation()
        var text = ""
        var failure: String?
        let start = ContinuousClock.now
        do {
            text = try await engine.transcribe(clip, options: TranscriptionOptions(language: language)).text
        } catch let error where !(error is CancellationError) && error as? EngineError != .cancelled {
            failure = String(describing: error)
        }
        return PreviewState(
            audioSeconds: clip.duration, recognitionSeconds: (ContinuousClock.now - start) / .seconds(1), text: text,
            failure: failure)
    }
}

/// How far the shown texts of one or more recordings agree with what came later.
public struct PreviewAgreement: Sendable, Equatable {
    /// Words shown, counted again in every refresh.
    public var shownWords = 0
    /// Of these: words that stand at the matching place of the final text. Text and final text are
    /// laid side by side with the fewest word changes, so one inserted word does not turn
    /// everything after it into an error.
    public var stableWords = 0
    /// Of these: words with exactly the same word number in the final text. A lower bound.
    public var samePositionWords = 0
    /// Words shown, each counted once however long it stood there.
    public var distinctWords = 0
    /// Of these: words that later changed or vanished at least once.
    public var changedWords = 0

    public var stability: Double? { Self.share(stableWords, of: shownWords) }
    public var strictStability: Double? { Self.share(samePositionWords, of: shownWords) }
    public var flicker: Double? { Self.share(changedWords, of: distinctWords) }

    public init() {}

    /// - Parameter hiddenWords: How many words at the end of every shown text are held back,
    ///   because the last word is often only half spoken. The final text is always complete.
    public init(shown texts: [String], final: String, hiddenWords: Int = 0) {
        let final = TextNormalizer.words(in: final)
        let states = texts.map { Array(TextNormalizer.words(in: $0).dropLast(hiddenWords)) }
        for state in states {
            shownWords += state.count
            samePositionWords += zip(state, final).count { $0 == $1 }
            stableWords += zip(state, Self.partners(of: state, inBeginningOf: final)).count { word, partner in
                partner.map { final[$0] == word } ?? false
            }
        }

        // Follows every shown word from refresh to refresh. `changed[i]` belongs to word i of the
        // current state.
        var changed: [Bool] = []
        var current: [String] = []
        for (index, next) in (states + [final]).enumerated() {
            var nextChanged = [Bool](repeating: false, count: next.count)
            var continued = Set<Int>()
            for (word, partner) in Self.partners(of: current, inBeginningOf: next).enumerated() {
                let isSame = partner.map { next[$0] == current[word] } ?? false
                if !isSame, !changed[word] {
                    changed[word] = true
                    changedWords += 1
                }
                if let partner {
                    nextChanged[partner] = changed[word]
                    continued.insert(partner)
                }
            }
            // Words that appear in the final text only were never part of a preview.
            if index < states.count { distinctWords += next.count - continued.count }
            changed = nextChanged
            current = next
        }
    }

    public static func + (a: PreviewAgreement, b: PreviewAgreement) -> PreviewAgreement {
        var sum = a
        sum.shownWords += b.shownWords
        sum.stableWords += b.stableWords
        sum.samePositionWords += b.samePositionWords
        sum.distinctWords += b.distinctWords
        sum.changedWords += b.changedWords
        return sum
    }

    private static func share(_ part: Int, of whole: Int) -> Double? {
        whole == 0 ? nil : Double(part) / Double(whole)
    }

    /// For every word of `text` the index of the word it corresponds to in `later`, or `nil`.
    /// `text` is read as the beginning of `later`: what `later` has beyond it costs nothing.
    /// Order of importance: few word changes, many equal words, words replaced rather than dropped.
    static func partners(of text: [String], inBeginningOf later: [String]) -> [Int?] {
        guard !text.isEmpty else { return [] }
        let change = 1 << 32
        let equal = -(1 << 16)
        func pair(_ a: String, _ b: String) -> Int { a == b ? equal : change }
        let gap = change + 1

        var table = [(0...later.count).map { $0 * gap }]
        for (row, word) in text.enumerated() {
            var line = [(row + 1) * gap]
            for (column, other) in later.enumerated() {
                line.append(min(table[row][column] + pair(word, other), table[row][column + 1] + gap, line[column] + gap))
            }
            table.append(line)
        }

        var result = [Int?](repeating: nil, count: text.count)
        var row = text.count
        var column = table[row].indices.min { table[row][$0] < table[row][$1] } ?? 0
        while row > 0 {
            let cost = table[row][column]
            if column > 0, cost == table[row - 1][column - 1] + pair(text[row - 1], later[column - 1]) {
                result[row - 1] = column - 1
                row -= 1
                column -= 1
            } else if cost == table[row - 1][column] + gap {
                row -= 1
            } else {
                column -= 1
            }
        }
        return result
    }
}

/// The figures of a preview run.
public struct PreviewScore: Sendable {
    public let report: PreviewReport

    public init(_ report: PreviewReport) { self.report = report }

    /// One entry per recording.
    public func agreements(hiddenWords: Int = 0) -> [PreviewAgreement] {
        report.pieces.map {
            PreviewAgreement(shown: $0.states.map(\.text), final: $0.final.text, hiddenWords: hiddenWords)
        }
    }

    /// All shown texts that were recognized from about `seconds` of audio.
    public func agreement(atSeconds seconds: Double, hiddenWords: Int = 0) -> PreviewAgreement {
        report.pieces.reduce(PreviewAgreement()) { sum, piece in
            let texts = piece.states.filter { abs($0.audioSeconds - seconds) < 0.01 }.map(\.text)
            return sum + PreviewAgreement(shown: texts, final: piece.final.text, hiddenWords: hiddenWords)
        }
    }

    public var states: [PreviewState] { report.pieces.flatMap(\.states) }
    public var emptyStates: Int { states.count { TextNormalizer.words(in: $0.text).isEmpty } }
    public var failures: Int { (states + report.pieces.map(\.final)).count { $0.failure != nil } }

    /// Times of all recognitions of about `seconds` of audio.
    public func recognitionSeconds(atSeconds seconds: Double) -> [Double] {
        states.filter { abs($0.audioSeconds - seconds) < 0.01 }.map(\.recognitionSeconds)
    }

    /// Computing time of all refreshes, without the final recognition, per second of audio.
    public var load: Double? {
        let audio = report.pieces.reduce(0) { $0 + $1.final.audioSeconds }
        return audio == 0 ? nil : states.reduce(0) { $0 + $1.recognitionSeconds } / audio
    }
}
