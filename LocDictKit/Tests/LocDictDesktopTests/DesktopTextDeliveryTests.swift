import AppKit
import Foundation
import LocDictCore
import Synchronization
import Testing
@testable import LocDictDesktop

// Nothing in this file touches the real desktop: no key is pressed, no window moves, and the
// clipboard is neither read nor written.

private let editor = DesktopApp(processID: 101, bundleID: "example.editor")
private let browser = DesktopApp(processID: 202, bundleID: "example.browser")
private let run = RunID(1)
private let sentence = "The meeting starts at ten."

private func field(
    _ name: String, role: String? = "AXTextArea", x: CGFloat? = nil, hasCursor: Bool = true, isSecure: Bool = false
) -> FocusedField {
    FocusedField(
        identity: .init(object: name as CFString), role: role, position: x.map { CGPoint(x: $0, y: 20) },
        hasCursor: hasCursor, isSecure: isSecure)
}

private func settings(_ style: InsertionStyle = .typing, adapt: Bool = false) -> DictationSettings {
    DictationSettings(adaptToContext: adapt, insertion: style)
}

// MARK: - Double

/// A desktop with two apps, a clipboard and a clock. Writes down everything that changes something.
private actor FakeDesktop: DesktopSystem {
    enum Action: Equatable {
        case activate(DesktopApp)
        case type(String)
        case pasteShortcut
        case backUpClipboard
        case put(ClipboardEntry)
        case restore(ClipboardContent)
        case wait(TimeInterval)
        case readField(DesktopApp)
        case readText(DesktopApp)
    }

    private(set) var actions: [Action] = [] {
        didSet { if actions.count > oldValue.count, let latest = actions.last { reaction?(self, latest) } }
    }

    var front: DesktopApp? = editor
    var running: [DesktopApp] = [editor, browser]
    var permission = InsertionPermission.granted
    var fields: [pid_t: AccessReading<FocusedField>] = [101: .value(field("body"))]
    var context: AccessReading<TextContext> = .unavailable
    /// Number of waits until an activated app is in front; `nil`: it never gets there.
    var waitsUntilActivated: Int? = 0
    /// The number of chunks the system takes before it refuses.
    var acceptedChunks = Int.max
    var acceptsPasteShortcut = true
    var clipboardIsReadable = true
    var refusedClipboardWrites = 0
    /// Takes the place of writing to the clipboard, for writes that take time.
    var slowWrite: (@Sendable (String) async -> Int?)?
    var original = ClipboardContent(items: [[.init(type: "public.utf8-plain-text", data: Data("copied earlier".utf8))]])
    /// Runs at every wait: things that happen meanwhile.
    var meanwhile: (@Sendable (isolated FakeDesktop) -> Void)?
    /// Runs right after every action: things the user does at that very moment.
    var reaction: (@Sendable (isolated FakeDesktop, Action) -> Void)?

    var clipboardTellsItsChangeCount = true
    private var changeCount = 7
    private var activating: DesktopApp?

    func set(_ change: @Sendable (isolated FakeDesktop) -> Void) { change(self) }
    func somebodyCopies() { changeCount += 1 }
    func clear() { actions = [] }

    var typed: [String] { actions.compactMap { if case .type(let chunk) = $0 { chunk } else { nil } } }
    var put: [ClipboardEntry] { actions.compactMap { if case .put(let entry) = $0 { entry } else { nil } } }
    var waits: [TimeInterval] { actions.compactMap { if case .wait(let time) = $0 { time } else { nil } } }
    /// Everything that reaches an app or the clipboard.
    var effects: [Action] {
        actions.filter {
            switch $0 {
            case .wait, .readField, .readText: false
            default: true
            }
        }
    }

    func wait(_ seconds: TimeInterval) {
        actions.append(.wait(seconds))
        meanwhile?(self)
        guard let remaining = waitsUntilActivated, let app = activating else { return }
        waitsUntilActivated = remaining - 1
        if remaining <= 1 { arrive(app) }
    }

    private func arrive(_ app: DesktopApp) {
        front = app
        activating = nil
    }

    func frontmostApp() -> DesktopApp? { front }
    func isRunning(_ app: DesktopApp) -> Bool { running.contains(app) }
    func activate(_ app: DesktopApp) {
        actions.append(.activate(app))
        if waitsUntilActivated == 0 { arrive(app) } else { activating = app }
    }
    func permission(for app: DesktopApp?) -> InsertionPermission { permission }
    func focusedField(in app: DesktopApp) -> AccessReading<FocusedField> {
        actions.append(.readField(app))
        return fields[app.processID] ?? .unavailable
    }
    func textAroundCursor(in app: DesktopApp) -> AccessReading<TextContext> {
        actions.append(.readText(app))
        return context
    }
    func type(_ chunk: String) -> Bool {
        guard typed.count < acceptedChunks else { return false }
        actions.append(.type(chunk))
        return true
    }
    func sendPasteShortcut() -> Bool {
        guard acceptsPasteShortcut else { return false }
        actions.append(.pasteShortcut)
        return true
    }
    func clipboardContent(within seconds: TimeInterval) -> ClipboardContent? {
        actions.append(.backUpClipboard)
        return clipboardIsReadable ? original : nil
    }
    func putOnClipboard(_ entry: ClipboardEntry) async -> Int? {
        actions.append(.put(entry))
        if let slowWrite { return await slowWrite(entry.text) }
        guard refusedClipboardWrites == 0 else {
            refusedClipboardWrites -= 1
            return nil
        }
        changeCount += 1
        return changeCount
    }
    func clipboardChangeCount() -> Int? { clipboardTellsItsChangeCount ? changeCount : nil }
    func restoreClipboard(_ content: ClipboardContent, ifStillAt changeCount: Int) {
        if changeCount == self.changeCount { actions.append(.restore(content)) }
    }
}

private func makeDelivery(_ desktop: FakeDesktop) -> DesktopTextDelivery {
    DesktopTextDelivery(system: desktop, sleep: { await desktop.wait($0) })
}

/// Starts and ends a dictation in the editor. Afterwards the log is empty.
private func dictate(on desktop: FakeDesktop, with delivery: DesktopTextDelivery) async {
    await delivery.rememberTarget(for: run)
    await delivery.rememberField(for: run)
    await desktop.clear()
}

// MARK: - Delivery

@Suite(.timeLimit(.minutes(1))) struct DesktopTextDeliveryTests {
    private let desktop = FakeDesktop()
    private let delivery: DesktopTextDelivery

    init() { delivery = makeDelivery(desktop) }

    /// The text landed on the clipboard only, complete and not fitted to any surroundings.
    private func expectOnlyOnClipboard(_ text: String = sentence, sourceLocation: SourceLocation = #_sourceLocation) async {
        let effects = await desktop.effects
        #expect(effects == [.put(ClipboardEntry(text: text + " "))], sourceLocation: sourceLocation)
    }

    // MARK: Typing

    @Test func typesInChunksIntoTheAppInFront() async {
        await dictate(on: desktop, with: delivery)
        let outcome = await delivery.deliver(sentence, language: .english, settings: settings(), for: run)

        #expect(outcome == .inserted)
        let typed = await desktop.typed
        #expect(typed == TypingChunker.chunks(of: sentence + " "))
        #expect(typed.count == 2)
        #expect(await desktop.effects.count == typed.count, "the clipboard stays untouched")
        #expect(await desktop.waits.isEmpty)
    }

    @Test func refusedTypingLeavesTheTextOnTheClipboard() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.acceptedChunks = 0
            $0.context = .value(TextContext(before: "I think", after: ""))
        }
        let outcome = await delivery.deliver(sentence, language: .english, settings: settings(adapt: true), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        await expectOnlyOnClipboard()
    }

    @Test func typingRefusedHalfwayLeavesTheWholeTextOnTheClipboard() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.acceptedChunks = 1 }
        let outcome = await delivery.deliver(sentence, language: .english, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        #expect(await desktop.put == [ClipboardEntry(text: sentence + " ")])
    }

    /// The permission check says yes, the app says no: the app is right.
    @Test(arguments: InsertionStyle.allCases)
    func anAppThatRefusesOurQuestionsGetsNoText(style: InsertionStyle) async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.fields[101] = .refused }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(style), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        await expectOnlyOnClipboard()
    }

    @Test func aRefusalWhileReadingTheSurroundingsCounts() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.context = .refused }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(adapt: true), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        await expectOnlyOnClipboard()
    }

    // MARK: Pasting

    @Test func pastesAndRestoresTheClipboard() async {
        await dictate(on: desktop, with: delivery)
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .inserted)
        let original = await desktop.original
        #expect(await desktop.actions == [
            .readField(editor), .backUpClipboard, .put(ClipboardEntry(text: sentence + " ")),
            .readField(editor), .pasteShortcut, .wait(0.6), .restore(original),
        ])
    }

    @Test func whatWasCopiedInTheMeantimeStays() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.meanwhile = { $0.somebodyCopies() } }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.effects.last == .pasteShortcut)
    }

    @Test func aClipboardThatCannotBeBackedUpIsNotOverwritten() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.clipboardIsReadable = false }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.typed.joined() == sentence + " ")
        #expect(await desktop.put.isEmpty)
    }

    @Test func aClipboardThatCannotBeWrittenIsReplacedByTyping() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.refusedClipboardWrites = 1 }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.typed.joined() == sentence + " ")
        #expect(await desktop.put.count == 1)
        #expect(await !desktop.actions.contains(.pasteShortcut))
    }

    @Test func aRefusedPasteLeavesTheTextOnTheClipboard() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.acceptsPasteShortcut = false
            $0.context = .value(TextContext(before: "I think ", after: ""))
        }
        let outcome = await delivery.deliver(
            sentence, language: .english, settings: settings(.paste, adapt: true), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        #expect(await desktop.effects == [
            .backUpClipboard,
            .put(ClipboardEntry(text: "the meeting starts at ten. ")),
            // What stays on the clipboard is not fitted to a field: the user pastes it somewhere else.
            .put(ClipboardEntry(text: sentence + " ")),
        ])
    }

    @Test func whatTheUserCopiedBeforeThePasteIsNotPasted() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.reaction = { desktop, action in
                // The second look at the field comes right before the clipboard is checked.
                if action == .readField(editor), desktop.put.count == 1, desktop.typed.isEmpty { desktop.somebodyCopies() }
            }
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.effects == [
            .backUpClipboard, .put(ClipboardEntry(text: sentence + " ")),
        ] + TypingChunker.chunks(of: sentence + " ").map { .type($0) }, "neither pasted nor replaced")
    }

    @Test func aClipboardThatStopsAnsweringIsReplacedByTyping() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.clipboardTellsItsChangeCount = false }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.typed.joined() == sentence + " ")
        #expect(await !desktop.actions.contains(.pasteShortcut))
        #expect(await desktop.effects.last == .restore(desktop.original))
    }

    @Test func cancellationDoesNotShortenTheWaitBeforeRestoring() async {
        let desktop = desktop
        let delivery = DesktopTextDelivery(system: desktop, sleep: { seconds in
            try Task.checkCancellation()
            await desktop.wait(seconds)
        })
        await dictate(on: desktop, with: delivery)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)
        }
        #expect(await task.value == .inserted)
        #expect(await desktop.waits == [0.6])
    }

    // MARK: Where the text goes

    @Test(arguments: [editor, browser])
    func withoutPermissionOnlyTheClipboardIsUsed(front: DesktopApp) async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.permission = .denied
            $0.front = front
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.permissionMissing))
        await expectOnlyOnClipboard()
    }

    @Test func withoutPermissionNoAppIsAskedForItsField() async {
        await desktop.set { $0.permission = .denied }
        await delivery.rememberTarget(for: run)
        await delivery.rememberField(for: run)
        _ = await delivery.deliver(sentence, language: nil, settings: settings(adapt: true), for: run)

        #expect(await desktop.actions == [.put(ClipboardEntry(text: sentence + " "))])
    }

    @Test func aTargetThatHasQuitGetsNothing() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.front = browser
            $0.running = [browser]
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.targetGone))
        await expectOnlyOnClipboard()
    }

    @Test func bringsTheTargetBackBeforeReadingAndTyping() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.front = browser
            $0.waitsUntilActivated = 3
            $0.context = .value(TextContext(before: "I think", after: ""))
        }
        let outcome = await delivery.deliver(sentence, language: .english, settings: settings(adapt: true), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.actions == [
            .activate(editor), .wait(0.03), .wait(0.03), .wait(0.03), .readField(editor), .readText(editor),
            .readField(editor), .type(" the meeting s"), .type("tarts at ten. "),
        ])
    }

    @Test func givesUpOnATargetThatDoesNotComeToTheFront() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.front = browser
            $0.waitsUntilActivated = nil
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.targetNotReachable))
        #expect(await desktop.waits.count == 20)
        #expect(await desktop.effects == [.activate(editor), .put(ClipboardEntry(text: sentence + " "))])
    }

    @Test func noticesThatTheTargetQuitsWhileItIsBroughtBack() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.front = browser
            $0.waitsUntilActivated = nil
            $0.meanwhile = { $0.running = [browser] }
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
        #expect(outcome == .onClipboard(.targetGone))
    }

    @Test func anotherFieldOfTheTargetGetsNothing() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.fields[101] = .value(field("search", role: "AXTextField")) }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.fieldChanged))
        await expectOnlyOnClipboard()
    }

    @Test func anotherFieldAfterBringingTheTargetBackGetsNothing() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.front = browser
            $0.waitsUntilActivated = 1
            $0.fields[101] = .value(field("search", role: "AXTextField"))
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.fieldChanged))
        #expect(await desktop.effects == [.activate(editor), .put(ClipboardEntry(text: sentence + " "))])
    }

    /// The user moves on to another field of the same app while the insertion is being prepared.
    @Test(arguments: InsertionStyle.allCases, [false, true])
    func anotherFieldDuringThePreparationsGetsNothing(style: InsertionStyle, isSecure: Bool) async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.reaction = { desktop, action in
                if action == (style == .paste ? .backUpClipboard : .readText(editor)) {
                    desktop.fields[101] = .value(field("other", isSecure: isSecure))
                }
            }
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(style, adapt: true), for: run)

        #expect(outcome == .onClipboard(.fieldChanged))
        #expect(await desktop.typed.isEmpty)
        #expect(await !desktop.actions.contains(.pasteShortcut))
        #expect(await desktop.put.last == ClipboardEntry(text: sentence + " "))
    }

    /// The app is asked for its field once more before the first input, not before every chunk.
    @Test func theFieldIsNotReadAgainBetweenTwoChunks() async {
        await dictate(on: desktop, with: delivery)
        _ = await delivery.deliver(
            String(repeating: "word ", count: 11), language: nil, settings: settings(), for: run)
        #expect(await desktop.typed.count == 3)
        #expect(await desktop.actions.filter { $0 == .readField(editor) }.count == 2)
    }

    @Test(arguments: InsertionStyle.allCases)
    func aPasswordFieldGetsNothingWhenNoFieldWasRemembered(style: InsertionStyle) async {
        await desktop.set { $0.fields[101] = .value(field("page", hasCursor: false)) }
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.fields[101] = .value(field("password", isSecure: true)) }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(style), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        await expectOnlyOnClipboard()
    }

    /// Nothing else is read from a password field, so the real system reports it without a cursor.
    @Test(arguments: InsertionStyle.allCases, [false, true])
    func aPasswordFieldGetsNothingEvenWhenTheDictationStartedThere(style: InsertionStyle, hasCursor: Bool) async {
        await desktop.set { $0.fields[101] = .value(field("password", hasCursor: hasCursor, isSecure: true)) }
        await dictate(on: desktop, with: delivery)
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(style), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        await expectOnlyOnClipboard()
    }

    /// Fitting the text to its surroundings is switched on, and still nobody asks what is written in the field.
    @Test(arguments: InsertionStyle.allCases, [false, true])
    func theTextAroundTheCursorIsNeverReadInAPasswordField(style: InsertionStyle, startedThere: Bool) async {
        let password = field("password", isSecure: true)
        await desktop.set {
            $0.fields[101] = .value(startedThere ? password : field("page", hasCursor: false))
            $0.context = .value(TextContext(before: "made-up secret", after: ""))
        }
        // Not `dictate`: what is read while the dictation starts and ends counts too.
        await delivery.rememberTarget(for: run)
        await delivery.rememberField(for: run)
        await desktop.set { $0.fields[101] = .value(password) }
        let outcome = await delivery.deliver(
            sentence, language: .english, settings: settings(style, adapt: true), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        #expect(await desktop.actions.contains(.readField(editor)))
        #expect(await !desktop.actions.contains(.readText(editor)))
        await expectOnlyOnClipboard()
    }

    /// The same when the app with the password field has to be brought to the front first.
    @Test func theTextAroundTheCursorIsNotReadWhenThePasswordFieldComesBackToTheFront() async {
        await desktop.set { $0.fields[101] = .value(field("password", isSecure: true)) }
        await delivery.rememberTarget(for: run)
        await delivery.rememberField(for: run)
        await desktop.set { $0.front = browser }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(adapt: true), for: run)

        #expect(outcome == .onClipboard(.insertionRejected))
        #expect(await desktop.actions.contains(.activate(editor)))
        #expect(await !desktop.actions.contains(.readText(editor)))
    }

    @Test func anUnreadableFieldDoesNotPreventTheInsertion() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.fields[101] = .unavailable }
        #expect(await delivery.deliver(sentence, language: nil, settings: settings(), for: run) == .inserted)
    }

    @Test func anElementWithoutCursorIsNotRemembered() async {
        await desktop.set { $0.fields[101] = .value(field("button", role: "AXButton", hasCursor: false)) }
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.fields[101] = .value(field("body")) }
        #expect(await delivery.deliver(sentence, language: nil, settings: settings(), for: run) == .inserted)
    }

    @Test func withoutARememberedTargetTheTextGoesWhereTheCursorIs() async {
        await desktop.set { $0.front = browser }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .inserted)
        #expect(await desktop.typed.joined() == sentence + " ")
        #expect(await desktop.effects.count == 2)
    }

    @Test func withoutAnyAppInFrontTheTextGoesToTheClipboard() async {
        await desktop.set { $0.front = nil }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.targetNotReachable))
        await expectOnlyOnClipboard()
    }

    /// Keyboard input goes to whatever app is in front, so the look before the preparations is not enough.
    @Test(arguments: InsertionStyle.allCases)
    func anAppThatComesToTheFrontDuringThePreparationsGetsNothing(style: InsertionStyle) async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.reaction = { desktop, action in
                if action == .readText(editor) || action == .backUpClipboard { desktop.front = browser }
            }
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(style, adapt: true), for: run)

        #expect(outcome == .onClipboard(.targetNotReachable))
        #expect(await desktop.typed.isEmpty)
        #expect(await !desktop.actions.contains(.pasteShortcut))
        #expect(await desktop.put.last == ClipboardEntry(text: sentence + " "))
    }

    @Test func anAppThatComesToTheFrontBeforePastingGetsNothing() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.reaction = { desktop, action in if case .put = action { desktop.front = browser } } }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(.paste), for: run)

        #expect(outcome == .onClipboard(.targetNotReachable))
        #expect(await !desktop.actions.contains(.pasteShortcut))
        #expect(await desktop.put.last == ClipboardEntry(text: sentence + " "))
    }

    @Test func anAppThatComesToTheFrontBetweenTwoChunksGetsNothing() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.reaction = { desktop, action in if case .type = action { desktop.front = browser } } }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)

        #expect(outcome == .onClipboard(.targetNotReachable))
        #expect(await desktop.typed.count == 1)
        #expect(await desktop.put == [ClipboardEntry(text: sentence + " ")], "the whole text, not just the rest")
    }

    // MARK: Text

    @Test func fitsTheTextToItsSurroundings() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.context = .value(TextContext(before: "I think", after: ", but")) }
        _ = await delivery.deliver(sentence, language: .english, settings: settings(adapt: true), for: run)
        #expect(await desktop.typed.joined() == " the meeting starts at ten")
    }

    @Test func doesNotReadTheSurroundingsWhenFittingIsOff() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.context = .value(TextContext(before: "I think", after: "")) }
        _ = await delivery.deliver(sentence, language: .english, settings: settings(adapt: false), for: run)

        #expect(await desktop.typed.joined() == sentence + " ")
        #expect(await !desktop.actions.contains(.readText(editor)))
    }

    @Test func triesTheClipboardASecondTime() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.permission = .denied
            $0.refusedClipboardWrites = 1
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
        #expect(await desktop.put.count == 2)
        #expect(outcome == .onClipboard(.permissionMissing))
    }

    @Test func aClipboardThatRefusesTwiceIsNotReportedAsSuccess() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.permission = .denied
            $0.refusedClipboardWrites = 2
        }
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
        #expect(await desktop.put.count == 2)
        #expect(outcome == .notDelivered)
    }

    /// The first write hangs for good; the clipboard is fine again right after it.
    @Test func aWriteThatNeverReturnsDoesNotCostLaterDictations() async {
        let hold = DispatchSemaphore(value: 0)
        let writes = Mutex(0)
        await desktop.set {
            $0.permission = .denied  // Leaves only the clipboard.
            $0.slowWrite = { _ in
                let number = writes.withLock { $0 += 1; return $0 }
                return await limited(to: number == 1 ? 0.05 : 10) { _ in
                    if number == 1 { hold.wait() }
                    return number
                }
            }
        }
        for number in 1...4 {
            let run = RunID(number)
            await delivery.rememberTarget(for: run)
            let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
            #expect(outcome == .onClipboard(.permissionMissing), "dictation \(number)")
            await delivery.forget(run)
        }
        #expect(await desktop.put.count == 5, "only the first dictation needs a second try")
        hold.signal()
    }

    /// Both tries hang. What the user copies after that must not be replaced once the clipboard works again.
    @Test func aTextReportedAsLostIsNotWrittenLater() async {
        let clipboard = Mutex("copied earlier")
        let hold = DispatchSemaphore(value: 0)
        let isFinished = DispatchSemaphore(value: 0)
        await desktop.set {
            $0.permission = .denied
            $0.slowWrite = { text in
                await limited(to: 0.05) { isStillWanted in
                    defer { isFinished.signal() }
                    hold.wait()
                    guard isStillWanted() else { return nil }
                    clipboard.withLock { $0 = text }
                    return 8
                }
            }
        }
        await delivery.rememberTarget(for: run)
        let outcome = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
        #expect(outcome == .notDelivered)

        clipboard.withLock { $0 = "copied by the user afterwards" }
        for _ in 0..<2 { hold.signal() }
        for _ in 0..<2 { await finish(isFinished) }
        #expect(clipboard.withLock { $0 } == "copied by the user afterwards")
    }

    // MARK: Last text

    @Test func withoutADeliveryThereIsNoLastText() async {
        await dictate(on: desktop, with: delivery)
        #expect(await !delivery.hasLastText())
        #expect(await !delivery.copyLastText())
        #expect(await desktop.effects.isEmpty)
    }

    @Test(arguments: InsertionStyle.allCases)
    func anInsertedTextCanBeCopiedAgainAsItWasInserted(style: InsertionStyle) async {
        await dictate(on: desktop, with: delivery)
        await desktop.set { $0.context = .value(TextContext(before: "I think", after: ", but")) }
        _ = await delivery.deliver(sentence, language: .english, settings: settings(style, adapt: true), for: run)
        await delivery.forget(run)
        await desktop.clear()

        #expect(await delivery.hasLastText())
        #expect(await delivery.copyLastText())
        #expect(await desktop.actions == [.put(ClipboardEntry(text: " the meeting starts at ten"))])
    }

    @Test func aTextThatWasNotDeliveredCanBeCopiedLater() async {
        await dictate(on: desktop, with: delivery)
        await desktop.set {
            $0.permission = .denied
            $0.refusedClipboardWrites = 4
        }
        #expect(await delivery.deliver(sentence, language: nil, settings: settings(), for: run) == .notDelivered)
        #expect(await !delivery.copyLastText(), "the clipboard still refuses")
        await desktop.clear()

        #expect(await delivery.hasLastText())
        #expect(await delivery.copyLastText())
        await expectOnlyOnClipboard()
    }

    @Test func theNextDeliveryReplacesTheLastText() async {
        await dictate(on: desktop, with: delivery)
        _ = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
        await desktop.set { $0.permission = .denied }
        _ = await delivery.deliver("Second.", language: nil, settings: settings(), for: RunID(2))
        await desktop.clear()

        #expect(await delivery.copyLastText())
        await expectOnlyOnClipboard("Second.")
    }

    // MARK: Memory

    @Test func dictationsShareNothing() async {
        let second = RunID(2)
        await delivery.rememberTarget(for: run)
        await delivery.rememberField(for: run)
        await desktop.set {
            $0.front = browser
            $0.fields[202] = .value(field("address"))
        }
        await delivery.rememberTarget(for: second)
        await delivery.rememberField(for: second)
        #expect(await delivery.rememberedRuns == 2)

        await delivery.forget(run)
        #expect(await delivery.rememberedRuns == 1)
        await desktop.clear()

        // The second dictation knows its own app and field, not those of the first.
        #expect(await delivery.deliver(sentence, language: nil, settings: settings(), for: second) == .inserted)
        #expect(await desktop.actions.first == .readField(browser))
        await delivery.forget(second)
        #expect(await delivery.rememberedRuns == 0)
    }

    @Test func aForgottenTargetIsNotBroughtBack() async {
        await dictate(on: desktop, with: delivery)
        await delivery.forget(run)
        await desktop.set { $0.front = browser }
        _ = await delivery.deliver(sentence, language: nil, settings: settings(), for: run)
        #expect(await !desktop.actions.contains(.activate(editor)))
    }

    @Test func rememberingAFieldNeedsATarget() async {
        await delivery.rememberField(for: run)
        #expect(await delivery.rememberedRuns == 0)
        #expect(await desktop.actions.isEmpty)
    }
}

// MARK: - Parts

@Suite struct FocusedFieldTests {
    @Test func theSameElementIsTheSameField() {
        #expect(field("body").isSameField(as: field("body", x: 5)))
    }

    @Test func aRebuiltElementAtTheSamePlaceIsTheSameField() {
        #expect(field("old", x: 10).isSameField(as: field("new", x: 10)))
        #expect(!field("old", x: 10).isSameField(as: field("new", x: 11)))
        #expect(!field("old", x: 10).isSameField(as: field("new", role: "AXTextField", x: 10)))
    }

    @Test func missingDetailsAreNoMatch() {
        #expect(!field("old").isSameField(as: field("new")))
        #expect(!field("old", role: nil, x: 10).isSameField(as: field("new", role: nil, x: 10)))
    }

    @Test func aPasswordFieldIsAnotherField() {
        #expect(!field("name", x: 10).isSameField(as: field("password", x: 10, isSecure: true)))
    }
}

@Suite struct TextContextCutTests {
    private func cut(_ text: String, _ location: Int, _ length: Int = 0) -> TextContext? {
        TextContext(around: CFRange(location: location, length: length), in: text)
    }

    @Test func leavesOutTheSelection() {
        #expect(cut("one two three", 4, 3) == TextContext(before: "one ", after: " three"))
        #expect(cut("", 0) == TextContext(before: "", after: ""))
    }

    @Test func takesFiftyUnitsOnEachSide() {
        let text = String(repeating: "a", count: 60) + String(repeating: "b", count: 60)
        #expect(cut(text, 60) == TextContext(
            before: String(repeating: "a", count: 50), after: String(repeating: "b", count: 50)))
    }

    @Test func doesNotCutCharactersInHalf() {
        let nearly = String(repeating: "a", count: 49)
        let context = cut("😀" + nearly + nearly + "😀", 51)
        #expect(context == TextContext(before: nearly, after: nearly))
    }

    @Test(arguments: [(-1, 0), (0, -1), (4, 0), (2, 2), (1, Int.max)])
    func rejectsASelectionOutsideTheText(location: Int, length: Int) {
        #expect(cut("abc", location, length) == nil)
    }
}

@Suite struct ClipboardEntryTests {
    /// Builds the entry only; it is not put on any clipboard.
    @Test func isMarkedAsConfidentialAndStaysOnThisMac() {
        let item = ClipboardEntry(text: sentence).item()
        #expect(item.string(forType: .string) == sentence)
        #expect(item.types.map(\.rawValue).contains("org.nspasteboard.ConcealedType"))
        #expect(ClipboardEntry.options == .currentHostOnly)
    }
}

@Suite struct ClipboardContentTests {
    private func content(_ types: [String]) -> ClipboardContent {
        ClipboardContent(items: [[], types.map { .init(type: $0, data: Data()) }])
    }

    @Test func confidentialContentIsPutBackForThisMacOnly() {
        #expect(content(["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]).options == .currentHostOnly)
    }

    @Test func otherContentStaysAvailableOnOtherDevices() {
        #expect(content(["public.utf8-plain-text", "public.rtf"]).options == [])
        #expect(ClipboardContent(items: []).options == [])
    }

    // The items below exist in memory only.

    private func item(offering types: [NSPasteboard.PasteboardType], text: String?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let text { item.setString(text, forType: .string) }
        item.setDataProvider(NoData(), forTypes: types)
        return item
    }

    /// Some apps mark passwords this way: the mark is offered, but there is no data for it.
    @Test func aConfidentialMarkWithoutDataSurvivesTheBackup() throws {
        let original = item(offering: [ClipboardEntry.concealed], text: "secret")
        #expect(original.data(forType: ClipboardEntry.concealed) == nil)

        let content = ClipboardContent(items: [try #require(ClipboardContent.copy(of: original))])
        #expect(content.options == .currentHostOnly)
        let restored = try #require(content.pasteboardItems().first)
        #expect(restored.types.contains(ClipboardEntry.concealed))
        #expect(restored.string(forType: .string) == "secret")
    }

    @Test func otherFormatsWithoutDataAreLeftOut() {
        let copy = ClipboardContent.copy(of: item(offering: [.rtf], text: "text"))
        #expect(copy?.map(\.type) == [NSPasteboard.PasteboardType.string.rawValue])
    }

    /// The mark alone must not pass for a complete copy: restoring it would delete the content.
    @Test func anItemThatDeliversNothingCannotBeBackedUp() {
        #expect(ClipboardContent.copy(of: item(offering: [.string, ClipboardEntry.concealed], text: nil)) == nil)
        #expect(ClipboardContent.copy(of: NSPasteboardItem()) == [])
    }
}

private final class NoData: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {}
}

/// Time limits of clipboard access. The clipboard itself is only a list here.
@Suite(.timeLimit(.minutes(1))) struct LimitedWorkTests {
    /// A write that hangs must neither hold up a newer one nor replace its text later.
    @Test func aWriteThatWasHeldUpNeitherDelaysNorReplacesANewerOne() async {
        let written = Mutex<[Int]>([])
        let hold = DispatchSemaphore(value: 0)
        let isFinished = DispatchSemaphore(value: 0)

        let first = await limited(to: 0.05) { isStillWanted -> Int? in
            defer { isFinished.signal() }
            hold.wait()
            guard isStillWanted() else { return nil }
            written.withLock { $0.append(1) }
            return 1
        }
        #expect(first == nil)
        let second = await limited(to: 10) { _ in written.withLock { $0.append(2) }; return 2 }
        #expect(second == 2)

        hold.signal()
        await finish(isFinished)
        #expect(written.withLock { $0 } == [2])
    }

    @Test func workThatHasNotBegunInTimeIsSkipped() async {
        let queue = DispatchQueue(label: "test.busy")
        let hold = DispatchSemaphore(value: 0)
        let hasRun = Mutex(false)
        queue.async { hold.wait() }

        #expect(await limited(to: 0.02, on: queue) { _ in hasRun.withLock { $0 = true } } == nil)
        hold.signal()
        await withCheckedContinuation { done in queue.async { done.resume() } }
        #expect(hasRun.withLock { !$0 })
    }

    @Test func workInTimeIsStillWanted() async {
        #expect(await limited(to: 10) { isStillWanted in isStillWanted() } == true)
    }
}

/// Waits for blocking work without blocking the tests.
private func finish(_ work: DispatchSemaphore) async {
    await withCheckedContinuation { done in
        DispatchQueue.global().async { work.wait(); done.resume() }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct TimeLimitTests {
    /// Hanging work holds threads of the system. There are more hangers here than the system gives
    /// threads to dispatch queues, and the limit strikes all the same.
    @Test func theLimitStrikesHoweverMuchHangs() async {
        let hold = DispatchSemaphore(value: 0)
        let hanging = 300
        for _ in 0..<hanging {
            Task { _ = await limited(to: 0.2) { _ -> Int? in hold.wait(); return nil } }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let clock = ContinuousClock()
        let start = clock.now
        let answered = Mutex(false)
        Task {
            _ = await limited(to: 0.2) { _ -> Int? in hold.wait(); return nil }
            answered.withLock { $0 = true }
        }
        while !answered.withLock({ $0 }), clock.now - start < .seconds(8) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let inTime = answered.withLock { $0 }
        for _ in 0...hanging { hold.signal() }
        #expect(inTime, "the limit of 0.2 s did not strike within 8 s")
    }
}
