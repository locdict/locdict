import Testing
@testable import LocDictCore

@Suite struct PlausibilityFilterTests {
    @Test(arguments: ["", "   \n", ".", " ... ", ",.!? ", "…", "***"])
    func textWithoutWordsIsNoise(text: String) {
        #expect(!PlausibilityFilter.isPlausible(text: text, audioDuration: 5))
    }

    @Test func shortAnswersInShortRecordingsAreKept() {
        for text in ["Ja", "Sure thing", "7", "Bis morgen früh dann"] {
            #expect(PlausibilityFilter.isPlausible(text: text, audioDuration: 0.4))
        }
    }

    @Test func manyWordsInAShortRecordingAreInvented() {
        #expect(!PlausibilityFilter.isPlausible(text: "so we go home now", audioDuration: 0.59))
        #expect(!PlausibilityFilter.isPlausible(text: "so we\ngo home  now", audioDuration: 0.59))
        #expect(PlausibilityFilter.isPlausible(text: "so we go home", audioDuration: 0.59))
    }

    @Test func manyCharactersInAShortRecordingAreInvented() {
        let limit = String(repeating: "a", count: 32)
        #expect(!PlausibilityFilter.isPlausible(text: limit, audioDuration: 0.3))
        #expect(PlausibilityFilter.isPlausible(text: " \(limit.dropLast()) ", audioDuration: 0.3))
    }

    /// Phrases that models like to invent in silence are also things people really say. The
    /// filter judges by the length of the recording, never by a list of phrases.
    @Test(arguments: ["Vielen Dank.", "Thank you.", "Thanks for watching!", "Untertitel der Amara.org-Community"])
    func aSpokenPhraseIsKeptHoweverOftenModelsInventIt(text: String) {
        #expect(PlausibilityFilter.isPlausible(text: text, audioDuration: 1.2))
    }

    @Test func longerRecordingsMayContainAnyText() {
        let text = "The boat leaves at nine and returns at noon."
        #expect(PlausibilityFilter.isPlausible(text: text, audioDuration: 0.6))
        #expect(!PlausibilityFilter.isPlausible(text: text, audioDuration: 0.5))
    }
}
