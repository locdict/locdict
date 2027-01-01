import Testing
@testable import LocDictCore

@Suite struct RuleCorrectorTests {
    private func corrected(_ text: String) -> String {
        RuleCorrector(level: .corrected, language: .german).correct(text)
    }

    private func tidy(_ text: String, _ language: SpeechLanguage? = nil) -> String {
        RuleCorrector(level: .tidy, language: language).correct(text)
    }

    @Test func offChangesNothing() {
        let text = "  raw   text , without  period neue zeile "
        #expect(RuleCorrector(level: .off, language: nil).correct(text) == text)
    }

    @Test(arguments: [CorrectionLevel.corrected, .tidy])
    func blankTextStaysAsItIs(level: CorrectionLevel) {
        let corrector = RuleCorrector(level: level, language: nil)
        #expect(corrector.correct("") == "")
        #expect(corrector.correct("   ") == "   ")
    }

    // MARK: Corrected

    @Test func spacesAreCleanedUp() {
        #expect(corrected("  der   Zug \t kommt  ") == "Der Zug kommt.")
        #expect(corrected("morgen , sagte sie , regnet es !") == "Morgen, sagte sie, regnet es!")
        #expect(corrected("moment ... gleich") == "Moment... gleich.")
        #expect(corrected("erste\nzweite") == "Erste\nzweite.")
    }

    @Test func punctuationThatStartsAWordKeepsItsSpace() {
        #expect(corrected("open the .gitignore file") == "Open the .gitignore file.")
    }

    @Test func cleanTextStays() {
        for text in ["Der Zug kommt.", "Kommt er?", "Endlich!", "Mal sehen…"] {
            #expect(corrected(text) == text)
        }
    }

    @Test func firstLetterIsCapitalizedExceptInNamesWithInnerCapitals() {
        #expect(corrected("über den Fluss") == "Über den Fluss.")
        #expect(corrected("e-Mail ist da") == "E-Mail ist da.")
        #expect(corrected("iPhone laden") == "iPhone laden.")
        #expect(corrected("3 Äpfel") == "3 Äpfel.")
    }

    @Test func noPeriodAfterOtherPunctuation() {
        #expect(corrected("Wir brauchen:") == "Wir brauchen:")
        #expect(corrected("Guten Tag,") == "Guten Tag,")
        #expect(corrected("Sie rief: „Komm mit!“") == "Sie rief: „Komm mit!“")
        #expect(corrected("The sign says \"Closed.\"") == "The sign says \"Closed.\"")
    }

    @Test func periodFollowsQuotesAndBracketsWithoutPunctuation() {
        #expect(corrected("Das heißt „Steg“") == "Das heißt „Steg“.")
        #expect(corrected("Der Plan (siehe oben)") == "Der Plan (siehe oben).")
    }

    @Test func correctedLeavesSentenceStartsAndCommandsAlone() {
        #expect(corrected("eins ist da. zwei fehlt neue Zeile drei") == "Eins ist da. zwei fehlt neue Zeile drei.")
    }

    // MARK: Tidy

    @Test func sentenceStartsAreCapitalized() {
        #expect(tidy("der Tee ist fertig. wer will? alle! öl fehlt") == "Der Tee ist fertig. Wer will? Alle! Öl fehlt.")
        #expect(tidy("Das ist so. iPhone laden.") == "Das ist so. iPhone laden.")
    }

    @Test func periodsInsideASentenceDoNotCapitalize() {
        for text in [
            "Wir treffen uns z. B. morgen.",
            "Am 3. und 4. Tag regnet es.",
            "Stifte, Papier usw. liegen bereit.",
            "Pack something warm, e.g. a scarf.",
            "Moment... gleich.",
        ] {
            #expect(tidy(text) == text)
        }
    }

    @Test func commandsBecomeLineBreaks() {
        #expect(tidy("oben steht Rot neuer Absatz unten steht Blau", .german) == "Oben steht Rot\nunten steht Blau.")
        #expect(tidy("oben steht Rot Neue Zeile unten steht Blau", .german) == "Oben steht Rot\nunten steht Blau.")
        #expect(tidy("red on top new line blue below", .english) == "Red on top\nblue below.")
        #expect(tidy("red on top new paragraph blue below", .english) == "Red on top\nblue below.")
        #expect(tidy("oben neue Zeile neue Zeile unten") == "Oben\n\nunten.")
    }

    @Test func punctuationAroundACommandIsHandled() {
        #expect(tidy("Oben ist Rot. Neue Zeile. Unten ist Blau.") == "Oben ist Rot.\nUnten ist Blau.")
        #expect(tidy("Red on top. New line, blue below.") == "Red on top.\nBlue below.")
        #expect(tidy("Guten Tag, neue Zeile, wir kommen.") == "Guten Tag,\nwir kommen.")
    }

    @Test func aCommandAtTheEdgeKeepsItsLineBreak() {
        #expect(tidy("der Text endet hier neue Zeile") == "Der Text endet hier.\n")
        #expect(tidy("Der Text endet hier. Neue Zeile.") == "Der Text endet hier.\n")
        #expect(tidy("neue Zeile dann weiter") == "\nDann weiter.")
        #expect(tidy("Neue Zeile.") == "\n")
    }

    @Test func commandsFollowTheLanguage() {
        #expect(tidy("oben new line unten", .german) == "Oben new line unten.")
        #expect(tidy("top neue zeile bottom", .english) == "Top neue zeile bottom.")
        #expect(tidy("top new line bottom neue zeile end") == "Top\nbottom\nend.")
    }

    @Test func commandWordsInOrdinarySpeechStay() {
        #expect(tidy("They launched a new line of shoes.") == "They launched a new line of shoes.")
        #expect(tidy("Hier beginnt eine neue Zeile.") == "Hier beginnt eine neue Zeile.")
        #expect(tidy("Es gibt neue Zeilen.") == "Es gibt neue Zeilen.")
    }
}
