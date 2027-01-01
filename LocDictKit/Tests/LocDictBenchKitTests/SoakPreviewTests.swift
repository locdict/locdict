import LocDictCore
import Testing

@testable import LocDictBenchKit

@Suite struct SoakPreviewTests {
    private let begin = ContinuousClock.now

    /// Sorts what the display got into dictations that started at these seconds.
    private func counts(_ entries: [(Double, CountingDisplay.Event)], starts: [Double]) -> [SoakPreview] {
        CountingDisplay.byDictation(
            entries.map { (begin + .seconds($0.0), $0.1) }, starts: starts.map { begin + .seconds($0) })
    }

    @Test func everyDictationGetsItsOwnTexts() {
        // The first one is hidden only after the second has started, and the third shows nothing.
        let result = counts(
            [(1.1, .text), (2.1, .text), (3.01, .hide), (4.1, .text), (5, .hide), (5.2, .hide)], starts: [0, 3, 5.1])
        #expect(result == [
            SoakPreview(texts: 2, wasHidden: true), SoakPreview(texts: 1, wasHidden: true), SoakPreview(wasHidden: true),
        ])
    }

    @Test func aTextAfterHidingIsFound() {
        // Nobody can have a preview 0.4 s after pressing the key.
        let result = counts([(1.1, .text), (2, .hide), (2.5, .text), (4, .hide)], starts: [0, 2.1])
        #expect(result.map(\.lateTexts) == [1, 0])
        #expect(counts([(1, .hide), (9, .text)], starts: [0]).map(\.lateTexts) == [1])
    }

    @Test func aMissingHidingIsFound() {
        let result = counts([(1.1, .text), (4.1, .text), (5, .hide)], starts: [0, 3])
        #expect(result == [SoakPreview(texts: 1), SoakPreview(texts: 1, wasHidden: true)])
    }

    @Test func aTextWithoutContentIsNotCountedAsShown() async {
        let display = CountingDisplay()
        await display.show(LivePreviewText(finished: ""))
        await display.show(LivePreviewText(finished: "Ein Satz."))
        await display.show(nil)
        #expect(await display.entries.map(\.event) == [.text, .hide])
    }

    @Test func problemsAreNamed() {
        func problems(_ preview: SoakPreview, held: Double = 3, ended: Bool = true) -> [SoakProblem] {
            SoakRunner.problems(of: preview, held: held, ended: ended)
        }
        #expect(problems(SoakPreview(passes: 1, texts: 1, wasHidden: true)) == [])
        #expect(problems(SoakPreview(wasHidden: true)) == [.noPreview])
        #expect(problems(SoakPreview(wasHidden: true), held: 2.9) == [])
        #expect(problems(SoakPreview(passes: 3, wasHidden: true)) == [.noPreview])
        #expect(problems(SoakPreview(passes: 1, texts: 1, lateTexts: 1, wasHidden: true)) == [.textAfterHiding])
        #expect(problems(SoakPreview(passes: 1, texts: 1)) == [.previewNotHidden])
        #expect(problems(SoakPreview(passes: 1, texts: 1), ended: false) == [])
    }
}
