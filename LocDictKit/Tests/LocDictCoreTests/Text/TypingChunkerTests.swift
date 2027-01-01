import Testing
@testable import LocDictCore

@Suite struct TypingChunkerTests {
    private func lengths(_ chunks: [String]) -> [Int] { chunks.map(\.utf16.count) }

    /// Compares code units, because `==` on strings ignores how accents are encoded.
    private func rejoins(_ chunks: [String], to text: String) -> Bool {
        chunks.flatMap { Array($0.utf16) } == Array(text.utf16)
    }

    @Test func emptyAndTinyTexts() {
        #expect(TypingChunker.chunks(of: "") == [])
        #expect(TypingChunker.chunks(of: "x") == ["x"])
        #expect(TypingChunker.chunks(of: "Short note.") == ["Short note."])
    }

    @Test(arguments: [
        (20, [20]), (21, [10, 11]), (40, [20, 20]), (41, [13, 14, 14]), (61, [15, 15, 15, 16]),
    ])
    func chunksAreEvenlyLong(length: Int, expected: [Int]) {
        #expect(lengths(TypingChunker.chunks(of: String(repeating: "a", count: length))) == expected)
    }

    @Test func plainTextOfAnyLengthGivesFewEvenChunks() {
        let source = String(repeating: "The boat leaves at nine. ", count: 12)
        for length in 2...source.count {
            let text = String(source.prefix(length))
            let chunks = TypingChunker.chunks(of: text)
            let sizes = lengths(chunks)
            #expect(chunks.joined() == text)
            #expect(chunks.count == (length + 19) / 20)
            #expect(sizes.max()! - sizes.min()! <= 1, "length \(length): \(sizes)")
        }
    }

    @Test func aTrailingSpaceIsNeverSentAlone() {
        for length in [20, 40, 80, 100, 360, 720] {
            let chunks = TypingChunker.chunks(of: String(repeating: "a", count: length) + " ")
            #expect(chunks.last!.count > 1, "length \(length)")
        }
        // 20 characters, but 21 code units.
        let chunks = TypingChunker.chunks(of: String(repeating: "a", count: 18) + "😀 ")
        #expect(lengths(chunks) == [10, 11])
    }

    @Test func charactersStayWholeWithinTheLimit() {
        // Decomposed letters, emoji, flag, family (11 code units), CR LF.
        let source = String(repeating: "Gro\u{0308}ße 😀 🇪🇺 ok 👨‍👩‍👧‍👦 e\u{0301}\r\nEnde. ", count: 6)
        for length in 2...source.count {
            let text = String(source.prefix(length))
            let chunks = TypingChunker.chunks(of: text)
            #expect(rejoins(chunks, to: text))
            #expect(chunks.flatMap { Array($0) } == Array(text), "length \(length)")
            #expect(chunks.allSatisfy { $0.utf16.count <= 20 && $0.count > 1 }, "length \(length): \(chunks)")
        }
    }

    @Test func wideCharactersMayStandAloneWhenNothingElseFits() {
        let family = "👨‍👩‍👧‍👦"
        #expect(TypingChunker.chunks(of: family + family + " ") == [family, family + " "])
    }

    @Test func aCharacterLongerThanTheLimitIsDividedBetweenScalars() {
        let text = "a" + String(repeating: "\u{0301}", count: 30) + " 😀"
        let chunks = TypingChunker.chunks(of: text)
        #expect(rejoins(chunks, to: text))
        #expect(lengths(chunks).allSatisfy { (2...20).contains($0) })
    }

    @Test func customLimits() {
        #expect(TypingChunker.chunks(of: "abcdefg", maxLength: 5) == ["abc", "defg"])
        #expect(TypingChunker.chunks(of: "abcde", maxLength: 2) == ["a", "bc", "de"])
        // Too small to hold every scalar: treated as 2.
        #expect(TypingChunker.chunks(of: "😀ab", maxLength: 0) == ["😀", "ab"])
    }
}
