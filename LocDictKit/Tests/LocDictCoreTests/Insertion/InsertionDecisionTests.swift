import Testing
@testable import LocDictCore

@Suite struct InsertionDecisionTests {
    /// The normal case: permitted, target app still in front, same field.
    private func plan(
        permission: InsertionPermission = .granted, known: Bool = true, running: Bool = true,
        frontmost: Bool = true, field: FieldComparison = .same, style: InsertionStyle = .typing
    ) -> InsertionPlan {
        InsertionDecision.plan(for: InsertionFacts(
            permission: permission, targetKnown: known, targetRunning: running,
            targetIsFrontmost: frontmost, field: field, style: style
        ))
    }

    // MARK: - Plan

    @Test(arguments: InsertionStyle.allCases, [FieldComparison.same, .unknown])
    func insertsWhenTheTargetIsStillInFront(style: InsertionStyle, field: FieldComparison) {
        #expect(plan(field: field, style: style) == .insert(style))
    }

    @Test func anotherFieldOfTheTargetGetsNothing() {
        #expect(plan(field: .different) == .clipboardOnly(.fieldChanged))
    }

    @Test(arguments: InsertionStyle.allCases, [FieldComparison.same, .different, .unknown])
    func returnsToTheTargetWhenAnotherAppIsInFront(style: InsertionStyle, field: FieldComparison) {
        #expect(plan(frontmost: false, field: field, style: style) == .activateTargetThenInsert(style))
    }

    @Test(arguments: [FieldComparison.same, .different, .unknown])
    func aTargetThatHasQuitGetsNothing(field: FieldComparison) {
        #expect(plan(running: false, frontmost: false, field: field) == .clipboardOnly(.targetGone))
    }

    @Test func withoutPermissionNoWindowIsBroughtToTheFront() {
        #expect(plan(permission: .denied) == .clipboardOnly(.permissionMissing))
        #expect(plan(permission: .denied, frontmost: false) == .clipboardOnly(.permissionMissing))
        #expect(plan(permission: .denied, running: false, frontmost: false) == .clipboardOnly(.permissionMissing))
    }

    @Test func withoutAKnownTargetTheTextGoesWhereTheCursorIs() {
        #expect(plan(known: false, running: false, frontmost: false, field: .unknown) == .insert(.typing))
        #expect(plan(known: false, running: false, frontmost: false, field: .different) == .clipboardOnly(.fieldChanged))
    }

    @Test func everyCombinationKeepsTheSafetyRules() {
        var count = 0
        for permission in [InsertionPermission.granted, .denied] {
            for known in [true, false] {
                for running in [true, false] {
                    for frontmost in [true, false] {
                        for field in [FieldComparison.same, .different, .unknown] {
                            for style in InsertionStyle.allCases {
                                count += 1
                                let plan = plan(permission: permission, known: known, running: running,
                                                frontmost: frontmost, field: field, style: style)
                                let note: Comment = "\(permission) known:\(known) running:\(running) front:\(frontmost) \(field)"
                                switch plan {
                                case .insert(let chosen):
                                    #expect(permission == .granted, note)
                                    #expect(frontmost || !known, note)
                                    #expect(field != .different, note)
                                    #expect(chosen == style, note)
                                case .activateTargetThenInsert(let chosen):
                                    #expect(permission == .granted, note)
                                    #expect(known && running && !frontmost, note)
                                    #expect(chosen == style, note)
                                case .clipboardOnly(let reason):
                                    #expect((reason == .permissionMissing) == (permission == .denied), note)
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(count == 96)
    }

    // MARK: - Text

    private let midSentence = TextContext(before: "Wir sehen", after: ", oder?")

    private func text(
        _ text: String, context: TextContext?, adapt: Bool = true,
        language: SpeechLanguage? = .german, plan: InsertionPlan = .insert(.typing)
    ) -> String {
        InsertionDecision.text(
            text, context: context, settings: DictationSettings(adaptToContext: adapt), language: language, plan: plan
        )
    }

    @Test(arguments: [InsertionPlan.insert(.typing), .insert(.paste), .activateTargetThenInsert(.typing)])
    func insertedTextIsFittedToItsSurroundings(plan: InsertionPlan) {
        #expect(text("Das morgen.", context: midSentence, plan: plan) == " das morgen")
    }

    @Test func theLanguageIsPassedOn() {
        #expect(text("Das morgen.", context: midSentence, language: .english) == " Das morgen")
    }

    @Test func otherwiseTheTextOnlyGetsASpace() {
        #expect(text("Das morgen.", context: nil) == "Das morgen. ")
        #expect(text("Das morgen.", context: midSentence, adapt: false) == "Das morgen. ")
    }

    @Test(arguments: [ClipboardReason.permissionMissing, .targetGone, .fieldChanged, .insertionRejected])
    func textForTheClipboardIsNeverFitted(reason: ClipboardReason) {
        #expect(text("Das morgen.", context: midSentence, plan: .clipboardOnly(reason)) == "Das morgen. ")
    }

    @Test(arguments: ["Liste:\n", "Absatz.\n\n", "Zeile\r\n"])
    func noSpaceFollowsALineBreak(dictated: String) {
        #expect(text(dictated, context: nil) == dictated)
        #expect(text(dictated, context: midSentence, adapt: false) == dictated)
        #expect(text(dictated, context: midSentence, plan: .clipboardOnly(.targetGone)) == dictated)
        #expect(text(dictated, context: TextContext(before: "", after: "")) == dictated)
    }

    @Test func aLineBreakWithinTheTextChangesNothing() {
        #expect(text("Eins\nzwei", context: nil) == "Eins\nzwei ")
    }

    @Test(arguments: ["", " ", "\n"])
    func textWithoutVisibleCharactersStaysAsItIs(blank: String) {
        #expect(text(blank, context: nil) == blank)
        #expect(text(blank, context: midSentence, plan: .clipboardOnly(.targetGone)) == blank)
    }
}
