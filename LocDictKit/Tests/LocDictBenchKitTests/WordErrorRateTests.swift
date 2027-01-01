import Testing

@testable import LocDictBenchKit

@Suite struct TextNormalizerTests {
    @Test(arguments: [
        ("Guten Morgen, Welt!", "guten morgen welt"),
        ("Der T-Rex war’s.", "der t rex war s"),
        ("  Viel \n Platz\t hier ", "viel platz hier"),
        ("Ge\u{0308}ste u\u{0308}ben STRASSE Straße", "gëste üben strasse straße"),
        ("***", ""),
        ("", ""),
    ])
    func ignoresCaseAndPunctuation(text: String, expected: String) {
        #expect(TextNormalizer.words(in: text).joined(separator: " ") == expected)
    }

    @Test(arguments: [
        ("0", "null"), ("1", "eins"), ("12", "zwölf"), ("21", "einundzwanzig"), ("30", "dreißig"),
        ("100", "einhundert"), ("101", "einhunderteins"), ("342", "dreihundertzweiundvierzig"),
        ("1000", "eintausend"), ("1050", "eintausendfünfzig"), ("1963", "neunzehnhundertdreiundsechzig"),
        ("1800", "achtzehnhundert"), ("2026", "zweitausendsechsundzwanzig"),
        ("21000", "einundzwanzigtausend"), ("999999", "neunhundertneunundneunzigtausendneunhundertneunundneunzig"),
        ("007", "sieben"),
    ])
    func spellsOutWholeNumbers(digits: String, expected: String) {
        #expect(TextNormalizer.words(in: digits) == [expected])
    }

    @Test(arguments: [
        ("Es sind 7,25 Meter.", "es sind sieben komma zwei fünf meter"),
        ("1.500 Stück", "fünfzehnhundert stück"),
        ("1\u{00A0}500 Stück", "fünfzehnhundert stück"),
        ("1.000.000", "1000000"),
        ("am 3.12.", "am drei zwölf"),
        ("5% von 20€ und 3$", "fünf prozent von zwanzig euro und drei dollar"),
        ("bei 20°C", "bei zwanzig grad celsius"),
        ("1, 2, 3", "eins zwei drei"),
        ("A4", "a vier"),
        ("99999999999999999999999", "99999999999999999999999"),
    ])
    func alignsNumbersInSentences(text: String, expected: String) {
        #expect(TextNormalizer.words(in: text).joined(separator: " ") == expected)
    }

    @Test func canKeepDigits() {
        #expect(TextNormalizer.words(in: "Raum 12, bitte", spellingOutNumbers: false) == ["raum", "12", "bitte"])
    }
}

@Suite struct WordErrorsTests {
    private func errors(_ reference: String, _ recognized: String) -> WordErrors {
        WordErrors(reference: reference, recognized: recognized)
    }

    @Test func equalTextsHaveNoErrors() {
        let result = errors("der zug fährt um acht", "Der Zug fährt um 8.")
        #expect(result.total == 0)
        #expect(result.referenceWords == 5)
        #expect(!result.lostFirstWord && !result.lostLastWord)
    }

    @Test func countsEachKindOfError() {
        let substituted = errors("der rote ball rollt", "der tote ball rollt")
        #expect((substituted.substitutions, substituted.deletions, substituted.insertions) == (1, 0, 0))
        let missing = errors("der rote ball rollt", "der ball rollt")
        #expect((missing.substitutions, missing.deletions, missing.insertions) == (0, 1, 0))
        let added = errors("der ball rollt", "der rote ball rollt")
        #expect((added.substitutions, added.deletions, added.insertions) == (0, 0, 1))
        let mixed = errors("heute regnet es sehr stark im tal", "heute regnete es stark im tal draußen")
        #expect((mixed.substitutions, mixed.deletions, mixed.insertions) == (1, 1, 1))
    }

    @Test func handlesEmptyTexts() {
        let nothing = errors("drei kurze wörter", "")
        #expect((nothing.deletions, nothing.total) == (3, 3))
        #expect(nothing.lostFirstWord && nothing.lostLastWord)
        let invented = errors("", "vielen dank")
        #expect((invented.insertions, invented.total, invented.referenceWords) == (2, 2, 0))
        #expect(!invented.lostFirstWord && !invented.lostLastWord)
        #expect(errors("", "").total == 0)
    }

    @Test(arguments: [
        ("neun komma zehn", "komma zehn", true, false),
        ("neun komma zehn", "neun komma", false, true),
        ("bitte die tür schließen", "die tür", true, true),
        // Lost and, right next to it, misheard.
        ("guten morgen zusammen", "orgen zusammen", true, false),
        ("bis morgen abend", "bis morg", false, true),
        // Misheard is not lost.
        ("haus am see", "maus am see", false, false),
        ("haus am see", "haus am tee", false, false),
        // Lost in the middle.
        ("wir gehen jetzt nach hause", "wir gehen nach hause", false, false),
        // Something added before or after.
        ("alles klar", "ja alles klar danke", false, false),
        // Repeated and joined words are still there.
        ("gut gut", "gut", false, false),
        ("hong kong ist groß", "hongkong ist groß", false, false),
        ("er wohnt im hoch haus", "er wohnt im hochhaus", false, false),
    ])
    func findsLossesAtTheEnds(reference: String, recognized: String, first: Bool, last: Bool) {
        let result = errors(reference, recognized)
        #expect(result.lostFirstWord == first)
        #expect(result.lostLastWord == last)
    }
}
