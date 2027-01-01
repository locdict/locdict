import Testing

@testable import LocDictBenchKit

private func report(_ pieces: [(name: String, reference: String, text: String)]) -> BenchReport {
    BenchReport(
        engine: "test", language: "de", padding: 0, loadSeconds: 0,
        pieces: pieces.map {
            BenchPiece(name: $0.name, reference: $0.reference, text: $0.text, audioSeconds: 1, recognitionSeconds: 0.1)
        })
}

@Suite struct MedianTests {
    @Test func takesTheMiddle() {
        #expect(Statistics.median([]) == nil)
        #expect(Statistics.median([4]) == 4)
        #expect(Statistics.median([9, 1, 2]) == 2)
        #expect(Statistics.median([4, 1, 100, 2]) == 3)
    }

    @Test func meanAndPercentile() {
        #expect(Statistics.mean([]) == nil && Statistics.percentile([], 0.9) == nil)
        #expect(Statistics.mean([1, 2, 6]) == 3)
        #expect(Statistics.percentile([7], 0.9) == 7)
        #expect(Statistics.percentile([10, 9, 8, 7, 6, 5, 4, 3, 2, 1], 0.9) == 9)
        #expect(Statistics.percentile([3, 1, 2], 0.9) == 3)
    }
}

@Suite struct BenchScoreTests {
    @Test func addsUpErrorsInsteadOfAveragingRates() {
        let score = BenchScore(
            report([
                ("a", "ja", "nein"),
                ("b", "das ist ein satz mit genau neun wörtern drin", "Das ist ein Satz mit genau 9 Wörtern drin."),
            ]))
        #expect(score.words == 10)
        #expect(score.errors == 1)
        #expect(score.rate == 0.1)
    }

    @Test func countsEmptyTextsAndLosses() {
        let score = BenchScore(
            report([
                ("a", "eins zwei drei", ""), ("b", "eins zwei drei", "zwei drei"), ("c", "eins zwei drei", "eins zwei"),
            ]))
        #expect(score.emptyTexts == 1)
        #expect(score.lostFirstWords == 2)
        #expect(score.lostLastWords == 2)
    }

    @Test func keepsSilenceOutOfTheRate() {
        let score = BenchScore(report([("a", "guten tag", "guten tag"), ("b", "", "vielen dank"), ("c", "", "")]))
        #expect((score.pieces, score.words, score.errors) == (1, 2, 0))
        #expect((score.silentPieces, score.silentPiecesWithText) == (2, 1))
        #expect(BenchScore(report([("b", "", "")])).rate == nil)
    }

    @Test func failuresCountAsMissingWordsButNotAsTime() {
        var input = report([("a", "guten tag", "guten tag"), ("b", "guten abend", "")])
        input.pieces[1].failure = "recognitionFailed"
        input.pieces[1].recognitionSeconds = 60
        let score = BenchScore(input)
        #expect((score.failures, score.deletions) == (1, 2))
        #expect(score.medianRecognitionSeconds == 0.1)
    }
}

@Suite struct PairedComparisonTests {
    private func sentences(_ errors: (Int) -> (Int, Int)) -> [PairedErrors] {
        (0..<100).map {
            let (a, b) = errors($0)
            return PairedErrors(words: 10 + $0 % 7, errorsA: a, errorsB: b)
        }
    }

    @Test func sameInputGivesTheSameRange() throws {
        let input = sentences { ($0 % 3, $0 % 4) }
        let first = try PairedComparison(sentences: input)
        #expect(try PairedComparison(sentences: input) == first)
        #expect(first.lowerBound < first.difference && first.difference < first.upperBound)
        let otherSeed = try PairedComparison(sentences: input, seed: 2)
        #expect(otherSeed.lowerBound != first.lowerBound || otherSeed.upperBound != first.upperBound)
        #expect(abs(otherSeed.lowerBound - first.lowerBound) < 0.005)
    }

    @Test func randomNumbersNeverChange() {
        // Published reference values of SplitMix64 for the start value 1234567.
        var random = SplitMix64(seed: 1_234_567)
        #expect(random.next() == 6_457_827_717_110_365_317)
        #expect(random.next() == 3_203_168_211_198_807_973)
        var indices = SplitMix64(seed: 1)
        #expect((0..<1000).allSatisfy { _ in (0..<3).contains(indices.index(below: 3)) })
    }

    @Test func equalModelsAreNotTold() throws {
        let identical = try PairedComparison(sentences: sentences { ($0 % 3, $0 % 3) })
        #expect((identical.lowerBound, identical.upperBound) == (0, 0))
        #expect(!identical.excludesZero)
        // Equally many errors, but on different sentences.
        let equal = try PairedComparison(sentences: sentences { ($0 % 2, 1 - $0 % 2) })
        #expect(equal.lowerBound < 0 && equal.upperBound > 0)
        #expect(!equal.excludesZero)
    }

    @Test func aClearlyBetterModelIsRecognized() throws {
        let result = try PairedComparison(sentences: sentences { ($0 % 5 == 0 ? 1 : 0, 1 + $0 % 2) })
        #expect(result.excludesZero)
        #expect(result.upperBound < 0)
        #expect(result.rateA < result.rateB)
    }

    @Test func comparesOnlyCommonRecordingsWithSpeech() throws {
        let a = report([
            ("1", "rot und blau", "rot und blau"), ("2", "auf und ab", "auf und ab"), ("3", "", "danke"),
            ("only a", "etwas anderes", ""),
        ])
        let b = report([("2", "Auf und ab.", "auf ab"), ("1", "rot und blau", "rot und grau"), ("3", "", "")])
        let result = try PairedComparison(a, b)
        #expect((result.words, result.errorsA, result.errorsB, result.sentences) == (6, 0, 2, 2))
    }

    @Test func recordingsOfTheSameSentenceBelongTogether() throws {
        let a = report([("1", "rot und blau", "rot und blau"), ("2", "auf und ab", ""), ("3", "rot und blau", "rot")])
        let result = try PairedComparison(a, a)
        #expect((result.words, result.errorsA, result.sentences) == (9, 5, 2))
    }

    @Test func refusesWhatCannotBeCompared() {
        let a = report([("1", "rot und blau", ""), ("2", "auf und ab", "")])
        #expect(throws: ComparisonError.differentReferences(name: "2")) {
            try PairedComparison(a, report([("1", "rot und blau", ""), ("2", "hin und her", "")]))
        }
        #expect(throws: ComparisonError.tooFewSentences) {
            try PairedComparison(a, report([("1", "rot und blau", "")]))
        }
    }
}
