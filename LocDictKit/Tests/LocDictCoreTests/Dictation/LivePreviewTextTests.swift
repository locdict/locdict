import Testing
@testable import LocDictCore

@Suite struct LivePreviewTextTests {
    private func split(_ text: String) -> [String] {
        let parts = LivePreviewText(splitting: text)
        #expect(parts.whole == text)
        return [parts.finished, parts.running]
    }

    @Test func aSentenceIsFinishedOnceMoreWordsFollow() {
        #expect(split("Das ist fertig. Und das") == ["Das ist fertig. ", "Und das"])
        #expect(split("Erstens! Zweitens? Drittens kommt") == ["Erstens! Zweitens? ", "Drittens kommt"])
    }

    /// The models close whatever they have heard with a period.
    @Test func aPeriodAtTheVeryEndSaysNothingYet() {
        #expect(split("Das ist vielleicht fertig.") == ["", "Das ist vielleicht fertig."])
        #expect(split("Eins. Zwei.") == ["Eins. ", "Zwei."])
    }

    @Test func abbreviationsAndNumbersEndNoSentence() {
        #expect(split("Wir treffen uns z. B. am 3. Januar bei Dr. Meier") == ["", "Wir treffen uns z. B. am 3. Januar bei Dr. Meier"])
        #expect(split("Das kostet ca. 3.5 Euro. Mehr nicht") == ["Das kostet ca. 3.5 Euro. ", "Mehr nicht"])
    }

    @Test func aLineBreakAloneEndsNoSentence() {
        #expect(split("Erste Zeile\nzweite Zeile") == ["", "Erste Zeile\nzweite Zeile"])
        #expect(split("Fertig.\nNeue Zeile") == ["Fertig.\n", "Neue Zeile"])
    }

    @Test func emptyAndSingleWords() {
        #expect(split("") == ["", ""])
        #expect(split("Hallo") == ["", "Hallo"])
        #expect(split("  ") == ["", "  "])
    }
}
