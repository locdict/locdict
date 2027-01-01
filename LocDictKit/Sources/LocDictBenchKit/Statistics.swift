import Foundation

public enum Statistics {
    /// The middle value, or `nil` without values.
    public static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// `nil` without values.
    public static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    /// The smallest value that at least this share of all values does not exceed, or `nil` without values.
    public static func percentile(_ values: [Double], _ share: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let rank = Int((share * Double(values.count)).rounded(.up))
        return values.sorted()[min(max(rank, 1), values.count) - 1]
    }
}

/// The figures of one run. The rate is all errors divided by all words, not a mean of rates per
/// recording; the two must never be mixed.
public struct BenchScore: Sendable, Equatable {
    /// Recordings with a reference text.
    public private(set) var pieces = 0
    public private(set) var words = 0
    public private(set) var substitutions = 0
    public private(set) var deletions = 0
    public private(set) var insertions = 0
    /// Recordings with speech but no recognized text. They also count as lost at start and end.
    public private(set) var emptyTexts = 0
    public private(set) var lostFirstWords = 0
    public private(set) var lostLastWords = 0
    /// Recordings without a reference text (silence, noise), and how many of them produced text.
    /// They are not part of the error rate.
    public private(set) var silentPieces = 0
    public private(set) var silentPiecesWithText = 0
    /// Recordings on which the engine reported an error. Their words count as missing.
    public private(set) var failures = 0
    /// Over all recordings the engine finished.
    public private(set) var medianRecognitionSeconds: Double?

    public var errors: Int { substitutions + deletions + insertions }
    public var rate: Double? { words == 0 ? nil : Double(errors) / Double(words) }

    public init(_ report: BenchReport) {
        for piece in report.pieces {
            if piece.failure != nil { failures += 1 }
            let recognizedNothing = TextNormalizer.words(in: piece.text).isEmpty
            let result = WordErrors(reference: piece.reference, recognized: piece.text)
            guard result.referenceWords > 0 else {
                silentPieces += 1
                if !recognizedNothing { silentPiecesWithText += 1 }
                continue
            }
            pieces += 1
            words += result.referenceWords
            substitutions += result.substitutions
            deletions += result.deletions
            insertions += result.insertions
            if recognizedNothing { emptyTexts += 1 }
            if result.lostFirstWord { lostFirstWords += 1 }
            if result.lostLastWord { lostLastWords += 1 }
        }
        medianRecognitionSeconds = Statistics.median(
            report.pieces.filter { $0.failure == nil }.map(\.recognitionSeconds))
    }
}

/// Errors of two models on the same sentence.
public struct PairedErrors: Sendable, Equatable {
    public var words: Int
    public var errorsA: Int
    public var errorsB: Int

    public init(words: Int, errorsA: Int, errorsB: Int) {
        self.words = words
        self.errorsA = errorsA
        self.errorsB = errorsB
    }
}

public enum ComparisonError: Error, Equatable, Sendable {
    /// The two runs used different reference texts for the same recording.
    case differentReferences(name: String)
    /// Fewer than two different sentences in common.
    case tooFewSentences
}

/// Two models on the same recordings, with the range the difference lies in with 95 % confidence.
///
/// The range comes from drawing the sentences again and again at random, with replacement
/// (paired bootstrap). The random numbers start from a fixed value: same input, same result.
public struct PairedComparison: Sendable, Equatable {
    public private(set) var words = 0
    public private(set) var errorsA = 0
    public private(set) var errorsB = 0
    /// Number of different sentences. Recordings of the same sentence are drawn together:
    /// they are not independent, and treating them as such would make the range too narrow.
    public private(set) var sentences = 0
    /// Error rate of A minus error rate of B. Negative: A makes fewer errors.
    public private(set) var difference = 0.0
    public private(set) var lowerBound = 0.0
    public private(set) var upperBound = 0.0

    public var rateA: Double { Double(errorsA) / Double(words) }
    public var rateB: Double { Double(errorsB) / Double(words) }
    /// `true` when the difference is unlikely to be chance.
    public var excludesZero: Bool { lowerBound > 0 || upperBound < 0 }

    /// Compares the recordings both runs have in common.
    public init(_ a: BenchReport, _ b: BenchReport) throws {
        let other = Dictionary(b.pieces.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        // Kept in the order of the list: a dictionary's order changes from run to run.
        var order: [[String]] = []
        var groups: [[String]: PairedErrors] = [:]
        for piece in a.pieces {
            guard let match = other[piece.name] else { continue }
            let reference = TextNormalizer.words(in: piece.reference)
            guard reference == TextNormalizer.words(in: match.reference) else {
                throw ComparisonError.differentReferences(name: piece.name)
            }
            guard !reference.isEmpty else { continue }
            if groups[reference] == nil { order.append(reference) }
            var group = groups[reference] ?? PairedErrors(words: 0, errorsA: 0, errorsB: 0)
            group.words += reference.count
            group.errorsA += WordErrors(reference: reference, recognized: TextNormalizer.words(in: piece.text)).total
            group.errorsB += WordErrors(reference: reference, recognized: TextNormalizer.words(in: match.text)).total
            groups[reference] = group
        }
        try self.init(sentences: order.compactMap { groups[$0] })
    }

    /// Every sentence must have at least one word.
    public init(sentences: [PairedErrors], repetitions: Int = 10_000, seed: UInt64 = 1) throws {
        precondition(repetitions > 0 && sentences.allSatisfy { $0.words > 0 })
        guard sentences.count >= 2 else { throw ComparisonError.tooFewSentences }
        self.sentences = sentences.count
        for sentence in sentences {
            words += sentence.words
            errorsA += sentence.errorsA
            errorsB += sentence.errorsB
        }
        difference = Double(errorsA - errorsB) / Double(words)

        var random = SplitMix64(seed: seed)
        let differences = (0..<repetitions).map { _ in
            var words = 0
            var errors = 0
            for _ in sentences.indices {
                let sentence = sentences[random.index(below: sentences.count)]
                words += sentence.words
                errors += sentence.errorsA - sentence.errorsB
            }
            return Double(errors) / Double(words)
        }.sorted()
        let cut = repetitions * 25 / 1000
        lowerBound = differences[cut]
        upperBound = differences[repetitions - 1 - cut]
    }
}

/// A small random number generator that gives the same sequence on every Mac and system version.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// Written out instead of using `Int.random`, whose method the standard library may change.
    mutating func index(below count: Int) -> Int {
        Int(next().multipliedFullWidth(by: UInt64(count)).high)
    }
}
