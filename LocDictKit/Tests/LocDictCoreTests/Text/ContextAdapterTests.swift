import Testing
@testable import LocDictCore

@Suite struct ContextAdapterTests {
    /// Sides that are not named are empty: start or end of the field.
    private func adapt(
        _ text: String, before: String = "", after: String = "", language: SpeechLanguage? = nil
    ) -> String {
        ContextAdapter.adapt(text, to: TextContext(before: before, after: after), language: language)
    }

    // MARK: - Unknown surroundings and empty text

    @Test(arguments: ["und dann", "A sentence.", " two  spaces", "Line\n"])
    func unknownSurroundingsOnlyAddATrailingSpace(text: String) {
        #expect(ContextAdapter.adapt(text, to: nil, language: .german) == text + " ")
    }

    @Test(arguments: ["", "  ", "\n", " \n\n"])
    func textWithoutVisibleCharactersStaysAsItIs(text: String) {
        #expect(adapt(text, before: "Hello", after: "world") == text)
        #expect(ContextAdapter.adapt(text, to: nil, language: nil) == text)
    }

    // MARK: - Start of a sentence

    @Test(arguments: ["", "   ", "Fertig. ", "Really?", "Wow! ", "Well… ", "First line\n", "First line\r\n", "One.\n  ", "One.\u{A0}"])
    func firstWordIsCapitalizedAtTheStartOfASentence(before: String) {
        #expect(adapt("morgen regnet es", before: before).hasSuffix("Morgen regnet es "))
    }

    @Test func umlautsAreCapitalized() {
        #expect(adapt("über den Zaun") == "Über den Zaun ")
    }

    @Test(arguments: ["iPhone laden", "eBook lesen", "e-Bike fahren"])
    func namesWithInnerCapitalsStayAtTheStartOfASentence(text: String) {
        #expect(adapt(text) == text + " ")
    }

    @Test func aCapitalInALaterWordDoesNotMatter() {
        #expect(adapt("das iPhone") == "Das iPhone ")
    }

    // MARK: - Within a sentence

    @Test(arguments: ["Wir warten", "Zimmer 12", "Wir warten,", "Wir warten;", "Wir warten -", "Wir warten –", "Wir warten  "])
    func functionWordsBecomeLowercaseWithinASentence(before: String) {
        #expect(adapt("Und lesen", before: before).hasSuffix("und lesen "))
    }

    @Test(arguments: ["Regen fällt", "Sie warten", "Ihr wartet", "I waited", "UND", "iPhone", "Undine wartet"])
    func otherWordsKeepTheirCapital(text: String) {
        #expect(adapt(text, before: "dass ") == text + " ")
    }

    @Test(arguments: ["Hinweis: ", "Hinweis (", "Er sagte: „", "(so)"])
    func caseStaysWhereThePositionIsUnclear(before: String) {
        #expect(adapt("Und jetzt", before: before).hasSuffix("Und jetzt "))
        #expect(adapt("jetzt nicht", before: before).hasSuffix("jetzt nicht "))
    }

    @Test func functionWordMayBeFollowedByPunctuation() {
        #expect(adapt("Aber, nun ja", before: "gut, ") == "aber, nun ja ")
        #expect(adapt("It's fine", before: "I think ") == "it's fine ")
    }

    @Test(arguments: ["A4 quer", "In-Ear Hörer", "An/Aus Schalter"])
    func functionWordAsPartOfALongerTermKeepsItsCapital(text: String) {
        #expect(adapt(text, before: "Bitte ") == text + " ")
    }

    @Test func functionWordsDependOnTheLanguage() {
        // "Die" is an article in German and a verb in English; "The" is no German word.
        #expect(adapt("Die Blumen", before: "nur ", language: .german) == "die Blumen ")
        #expect(adapt("Die Hard", before: "watch ", language: .english) == "Die Hard ")
        #expect(adapt("The garden", before: "in ", language: .english) == "the garden ")
        #expect(adapt("The Garden", before: "im Café ", language: .german) == "The Garden ")
        #expect(adapt("Die Blumen", before: "nur ") == "die Blumen ")
        #expect(adapt("The garden", before: "in ") == "the garden ")
        #expect(adapt("Die", before: "le ", language: SpeechLanguage(rawValue: "fr")) == "Die ")
    }

    // MARK: - Space before

    @Test(arguments: ["der", "Zimmer 12", "warm,", "Fertig.", "Hinweis:", "(so)", "100 %"])
    func wordsAreSeparated(before: String) {
        #expect(adapt("Regen", before: before) == " Regen ")
    }

    @Test(arguments: ["der ", "der\n", "der\t", "der\u{A0}"])
    func existingWhitespaceIsEnough(before: String) {
        #expect(adapt("Regen", before: before) == "Regen ")
    }

    @Test(arguments: [",", ".", ";", ":", "!", "?", ")", "]", "}", "…"])
    func noSpaceBeforeClosingPunctuation(mark: String) {
        #expect(adapt(mark + " Regen", before: "warm") == mark + " Regen ")
    }

    @Test(arguments: ["(", "[", "{", "„", "‚", "@", "#", "_"])
    func noSpaceAfterOpeningCharacters(mark: String) {
        #expect(adapt("Regen", before: "der " + mark) == "Regen ")
        #expect(adapt("Regen", before: "der" + mark) == "Regen ")
    }

    @Test(arguments: ["-", "–", "/"])
    func aStrokeWithinAWordGetsNoSpaceButADashDoes(stroke: String) {
        #expect(adapt("Regen", before: "Dauer" + stroke) == "Regen ")
        #expect(adapt("Regen", before: "warm " + stroke) == " Regen ")
        #expect(adapt("Regen", before: stroke) == " Regen ")
    }

    @Test(arguments: ["\"", "'", "“", "‘", "«", "»"])
    func quotationMarksOpenOrClose(mark: String) {
        #expect(adapt("Regen", before: "der " + mark) == "Regen ")
        #expect(adapt("Regen", before: mark) == "Regen ")
        #expect(adapt("Regen", before: "(" + mark) == "Regen ")
        #expect(adapt("Regen", before: "der" + mark) == " Regen ")
    }

    // MARK: - Space after

    @Test(arguments: ["", "morgen", "12", "„so“", "(so)", "\n", "\r\nNext line"])
    func spaceAfterAtTheEndAndBeforeWords(after: String) {
        #expect(adapt("Regen", after: after) == "Regen ")
    }

    @Test(arguments: [" morgen", "\tmorgen", ", morgen", ".", ")", "“", "-", "/"])
    func noSpaceAfterBeforeWhitespaceAndPunctuation(after: String) {
        #expect(adapt("Regen", after: after) == "Regen")
    }

    // MARK: - Final period

    @Test(arguments: [".", ",", ";", ":", "!", "?"])
    func periodGoesBeforePunctuation(next: String) {
        #expect(adapt("Es regnet.", after: next + " Mehr") == "Es regnet")
    }

    @Test func periodGoesWhenTheSentenceContinues() {
        #expect(adapt("Der Regen.", before: "Morgen kommt ", after: " am Abend.") == "der Regen")
        #expect(adapt("Der Regen.", before: "Morgen kommt ", after: "am Abend.") == "der Regen ")
        #expect(adapt("Es regnet.", after: "\u{A0}am Abend.") == "Es regnet")
    }

    @Test(arguments: ["Obst usw.", "z. B.", "apples etc.", "Seite 1234."])
    func periodStaysAfterShortWordsAndNumbers(text: String) {
        #expect(adapt(text, before: "Hinweis: ", after: " und mehr") == text)
    }

    @Test(arguments: [" Morgen", " 12", " (so)"])
    func periodStaysBeforeANewSentence(after: String) {
        #expect(adapt("Es regnet.", after: after) == "Es regnet.")
    }

    @Test func periodStaysAtTheEndOfALine() {
        #expect(adapt("Es regnet.") == "Es regnet. ")
        #expect(adapt("Es regnet.", after: "\nmorgen nicht") == "Es regnet. ")
    }

    @Test func otherFinalMarksStay() {
        #expect(adapt("Regnet es?", after: " morgen") == "Regnet es?")
    }

    // MARK: - Dictated line breaks at the edges

    @Test func leadingLineBreakStaysAndStartsASentence() {
        #expect(adapt("\nund dann", before: "Wir warten") == "\nUnd dann ")
        #expect(adapt(" \n\n Und dann", before: "Wir warten, ") == "\n\nUnd dann ")
    }

    @Test func trailingLineBreakStaysAndEndsTheLine() {
        #expect(adapt("Es regnet.\n") == "Es regnet.\n")
        #expect(adapt("Es regnet. \n\n ", after: "morgen nicht") == "Es regnet.\n\n")
        #expect(adapt("Es regnet.\n", after: ", oder") == "Es regnet.\n")
    }

    @Test func otherWhitespaceAtTheEdgesIsReplaced() {
        #expect(adapt("  es regnet \t") == "Es regnet ")
    }

    @Test func lineBreaksInsideTheTextAreUntouched() {
        #expect(adapt("eins\nzwei", before: "Liste: ") == "eins\nzwei ")
    }

    // MARK: - Selection and consecutive dictations

    @Test func replacingASelectionUsesTheTextOnBothSides() {
        // "Wir gehen [heute] nach Hause." with the bracketed word selected.
        #expect(adapt("Am Montag.", before: "Wir gehen ", after: " nach Hause.") == "am Montag")
    }

    @Test func consecutiveDictationsJoinCleanly() {
        var field = ""
        for part in ["es regnet.", "Und zwar stark", "Und lange."] {
            field += adapt(part, before: field)
        }
        #expect(field == "Es regnet. Und zwar stark und lange. ")
    }
}
