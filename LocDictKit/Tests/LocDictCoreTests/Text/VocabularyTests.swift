import Testing
@testable import LocDictCore

@Suite struct VocabularyTests {
    private func apply(_ rules: [(String, String)], to text: String) -> String {
        Vocabulary(rules: rules.map { VocabularyRule(spoken: $0.0, written: $0.1) }).apply(to: text)
    }

    // MARK: - Reading the file

    @Test func readsRulesAndSkipsCommentsAndBlankLines() {
        let vocabulary = Vocabulary(parsing: """
            # My words
            blue berry => Blueberry

              # indented comment
              Zebra fink   =>   Zebrafink
            """)
        #expect(vocabulary.rules == [
            VocabularyRule(spoken: "blue berry", written: "Blueberry"),
            VocabularyRule(spoken: "Zebra fink", written: "Zebrafink"),
        ])
    }

    @Test func malformedLinesAreSkippedAndReported() {
        let contents = """
            # Comment
            blue berry => Blueberry
            zebra fink
            zebra fink 0> Zebrafink
            nothing =>
            => Nothing
            one => two => three

            """
        #expect(Vocabulary(parsing: contents).rules == [VocabularyRule(spoken: "blue berry", written: "Blueberry")])
        #expect(Vocabulary.malformedLines(in: contents) == [
            "zebra fink", "zebra fink 0> Zebrafink", "nothing =>", "=> Nothing", "one => two => three",
        ])
    }

    @Test func readsWindowsLineEndings() {
        let vocabulary = Vocabulary(parsing: "# Words\r\nblue berry => Blueberry\r\n\r\nzebra fink => Zebrafink\r\n")
        #expect(vocabulary.rules.map(\.written) == ["Blueberry", "Zebrafink"])
    }

    @Test(arguments: ["", "  \n\n", "# only a comment"])
    func contentsWithoutRulesLeaveTextUnchanged(contents: String) {
        let vocabulary = Vocabulary(parsing: contents)
        #expect(vocabulary == Vocabulary())
        #expect(Vocabulary.malformedLines(in: contents).isEmpty)
        #expect(vocabulary.apply(to: "A blue berry.") == "A blue berry.")
    }

    // MARK: - Replacing

    @Test func replacesEveryOccurrenceIgnoringCase() {
        #expect(apply([("blue berry", "Blueberry")], to: "Blue Berry and BLUE BERRY, no berry")
            == "Blueberry and Blueberry, no berry")
    }

    @Test func ignoresCaseOfUmlauts() {
        #expect(apply([("ölmühle", "Oelmuehle")], to: "Die ÖLMÜHLE steht.") == "Die Oelmuehle steht.")
    }

    @Test(arguments: ["Seetang", "Tangsalat", "Übertang", "Tangöl", "Tang2", "7Tang"])
    func neverReplacesInsideAWord(text: String) {
        #expect(apply([("Tang", "X")], to: text) == text)
    }

    @Test func punctuationMayTouchTheWord() {
        #expect(apply([("zebra fink", "Zebrafink")], to: "„Zebra Fink“, (zebra fink) zebra fink-Lied, zebra fink.")
            == "„Zebrafink“, (Zebrafink) Zebrafink-Lied, Zebrafink.")
    }

    @Test func spokenFormMayContainSymbols() {
        #expect(apply([("C++", "Cpp"), ("a.b", "AB")], to: "C++ and a.b, not axb") == "Cpp and AB, not axb")
    }

    @Test func writtenFormIsTakenLiterally() {
        #expect(apply([("price tag", #"$1 \n $0"#)], to: "The price tag.") == #"The $1 \n $0."#)
    }

    @Test func longestSpokenFormWinsRegardlessOfOrder() {
        #expect(apply([("berry", "Beere"), ("blue berry", "Blueberry")], to: "blue berry, berry")
            == "Blueberry, Beere")
    }

    @Test func aShorterRuleMayRefineWhatALongerOneWrote() {
        #expect(apply([("kit", "Set"), ("garden tool", "Garden Kit")], to: "my garden tool") == "my Garden Set")
        // The other way round nothing is applied twice.
        #expect(apply([("kit", "garden tool"), ("garden tool", "Spade")], to: "my kit") == "my garden tool")
    }

    @Test func theFirstOfTwoRulesForTheSameWordWins() {
        #expect(apply([("fink", "Finch"), ("Fink", "Sparrow")], to: "a fink") == "a Finch")
    }

    @Test func aRuleMayOnlyChangeTheCase() {
        #expect(apply([("zebrafink", "ZebraFink")], to: "Zebrafink und zebrafink") == "ZebraFink und ZebraFink")
    }

    @Test func emptySpokenFormOrEmptyTextChangesNothing() {
        #expect(apply([("", "X"), (" ", "Y")], to: "a - b") == "a - b")
        #expect(apply([("a", "b")], to: "") == "")
    }

    // MARK: - Adding a rule

    @Test(arguments: ["", "one => two", "one => two\n", "one => two\r\n", "# comment"])
    func appendedLineIsReadBack(existing: String) {
        let rule = VocabularyRule(spoken: "zebra fink", written: "Zebrafink")
        let contents = existing + Vocabulary.line(for: rule)
        #expect(Vocabulary(parsing: contents).rules == Vocabulary(parsing: existing).rules + [rule])
        #expect(Vocabulary.malformedLines(in: contents).isEmpty)
    }

    @Test func appendedLineIsTrimmed() {
        #expect(Vocabulary.line(for: VocabularyRule(spoken: " zebra fink\n", written: "\tZebrafink "))
            == "\nzebra fink => Zebrafink\n")
    }

    @Test(arguments: [("", "a"), ("a", " "), ("#a", "b"), ("a => b", "c"), ("a", "b => c"), ("a\nb", "c"), ("a", "b\nc")])
    func rulesTheFormatCannotExpressGiveNoLine(spoken: String, written: String) {
        #expect(Vocabulary.line(for: VocabularyRule(spoken: spoken, written: written)) == "")
    }

    // MARK: - Hints

    @Test func hintsListEachWrittenFormOnce() {
        let vocabulary = Vocabulary(parsing: "zebra fink => Zebrafink\nblue berry => Blueberry\nzebra think => Zebrafink")
        #expect(vocabulary.hints == ["Zebrafink", "Blueberry"])
        #expect(Vocabulary().hints.isEmpty)
    }
}
