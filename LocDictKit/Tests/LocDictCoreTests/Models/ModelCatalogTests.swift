import Testing
@testable import LocDictCore

@Suite struct ModelCatalogTests {
    let catalog = ModelCatalog.standard

    @Test func theListHasAppleAndThreeAdditionalModels() {
        #expect(catalog.models.map(\.id) == [.apple, .cohereNano, .parakeetUltra, .cohereLarge])
        #expect(catalog.descriptor(for: .apple)?.source == .system)
        #expect(catalog.models.filter { $0.downloadBytes != nil }.count == 3)
        // Every profile belongs to its own model.
        #expect(catalog.models.allSatisfy { $0.profile.id == $0.id })
    }

    @Test func aStrongMacIsOfferedEverything() {
        let offered = catalog.offered(on: Machine(memoryGB: 32, chipGeneration: 4))
        #expect(offered.map(\.id) == [.apple, .cohereNano, .parakeetUltra, .cohereLarge])
    }

    @Test(arguments: [
        Machine(memoryGB: 8, chipGeneration: 4),
        Machine(memoryGB: 32, chipGeneration: 3),
        Machine(memoryGB: 64, chipGeneration: nil),
    ])
    func theLargeModelIsLeftOutWhereItDoesNotFit(machine: Machine) {
        #expect(catalog.offered(on: machine).map(\.id) == [.apple, .cohereNano, .parakeetUltra])
    }

    @Test func theRecommendedModelIsSmallAndOfferedEverywhere() {
        let weakest = Machine(memoryGB: 8, chipGeneration: 1)
        let recommended = catalog.recommendation(on: weakest)
        #expect(recommended?.id == .cohereNano)
        #expect((recommended?.downloadBytes ?? .max) < 1_000_000_000)
    }

    @Test func languagesAreKnownPerModel() {
        #expect(catalog.descriptor(for: .cohereNano)?.languages.includes(.german) == true)
        #expect(catalog.descriptor(for: .parakeetUltra)?.languages.includes(SpeechLanguage(rawValue: "ja")) == false)
        #expect(catalog.descriptor(for: .cohereLarge)?.languages.includes(SpeechLanguage(rawValue: "ja")) == true)
        #expect(catalog.descriptor(for: .apple)?.languages.includes(SpeechLanguage(rawValue: "xx")) == true)
    }

    /// Values that cost word ends without any error when one of them is mistyped: Apple's
    /// recognition gets silence around the audio, the others record a moment longer instead.
    @Test func everyModelProtectsTheEndsOfWords() throws {
        let apple = try #require(catalog.descriptor(for: .apple)).profile
        #expect(apple.padding == 0.5)
        #expect(apple.tailRecording == 0)
        for id in [EngineID.cohereNano, .parakeetUltra, .cohereLarge] {
            let profile = try #require(catalog.descriptor(for: id)).profile
            #expect(profile.tailRecording == 0.3)
            #expect(profile.padding == 0)
        }
        for descriptor in catalog.models {
            // Shorter recordings give no text; very short ones get no silence around them.
            #expect(descriptor.profile.minimumDuration == 0.3)
            #expect(descriptor.profile.paddingRange.lowerBound == 0.1)
        }
    }

    /// The three models that are downloaded were all measured to invent words once a part of a
    /// recording holds nothing but a pause. Apple's recognition gets the audio as it is.
    @Test func theDownloadedModelsGetShortenedPauses() {
        let shortened = catalog.models.filter { $0.profile.maximumPause == 2 }.map(\.id)
        #expect(Set(shortened) == [.cohereNano, .parakeetUltra, .cohereLarge])
        #expect(catalog.descriptor(for: .apple)?.profile.maximumPause == nil)
    }

    @Test func theLargeModelGetsMoreTime() {
        let large = catalog.descriptor(for: .cohereLarge)
        #expect(large?.profile.recognitionLimit == 60)
        #expect(large?.highEnergy == true)
    }

    @Test(arguments: [("Apple M4 Pro", 4), ("Apple M1", 1), ("Apple M5 Max", 5), ("Apple M12 Ultra", 12)])
    func theChipGenerationIsReadFromTheProcessorName(name: String, generation: Int) {
        #expect(Machine.chipGeneration(fromProcessorName: name) == generation)
    }

    @Test func unknownProcessorNamesGiveNoGeneration() {
        #expect(Machine.chipGeneration(fromProcessorName: "Intel(R) Core(TM) i7") == nil)
        #expect(Machine.chipGeneration(fromProcessorName: "") == nil)
    }
}
