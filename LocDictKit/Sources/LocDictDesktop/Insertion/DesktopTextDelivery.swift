import Foundation
import LocDictCore

/// Puts finished text into the app the user was writing in when the dictation started.
///
/// Where the text goes is decided by `InsertionDecision`. This actor collects the facts for that
/// decision, carries it out, and falls back to the clipboard whenever something does not work out.
///
/// Neither the dictated text nor anything read from other apps is ever logged or put into an error.
public actor DesktopTextDelivery: TextDelivery {
    /// Waiting times, in seconds. Every one of them is short: `deliver` must return within a few seconds.
    struct Timing: Sendable {
        /// Bringing an app to the front takes effect a moment later. Look this often ...
        var activationChecks = 20
        /// ... with this much time between two looks.
        var activationInterval: TimeInterval = 0.03
        /// The other app reads the clipboard some time after ⌘V. Restoring the previous content
        /// after 0.25 seconds was too early for slow apps.
        var beforeClipboardRestore: TimeInterval = 0.6
        /// Limit for reading the previous clipboard content. The app that copied it may have to
        /// produce the data first.
        var clipboardBackup: TimeInterval = 1
    }

    /// What was noted for one dictation.
    private struct Memory {
        var target: DesktopApp?
        var field: FocusedField?
    }

    /// The state of the desktop, and what follows from it.
    private struct Situation {
        var plan: InsertionPlan
        /// The app the text is inserted into.
        var place: DesktopApp?
        /// What the cursor's place has against the text, whatever the plan says.
        var obstacle: ClipboardReason?
    }

    private enum Attempt {
        case inserted
        case failed(ClipboardReason)
    }

    private let system: any DesktopSystem
    private let timing: Timing
    private let sleep: Sleeper
    private var memories: [RunID: Memory] = [:]
    /// The text of the latest delivery, whatever became of it. Kept in memory only, until the next delivery.
    private var lastText: String?

    public init() {
        self.init(system: LiveDesktopSystem())
    }

    init(system: any DesktopSystem, timing: Timing = Timing(), sleep: @escaping Sleeper = realSleep) {
        self.system = system
        self.timing = timing
        self.sleep = sleep
    }

    /// Number of dictations something is remembered for.
    var rememberedRuns: Int { memories.count }

    // MARK: - TextDelivery

    public func rememberTarget(for run: RunID) async {
        memories[run] = Memory(target: await system.frontmostApp())
    }

    public func rememberField(for run: RunID) async {
        // Without the permission there is nothing to compare later, and asking could bring up a system dialog.
        guard let target = memories[run]?.target,
              await system.permission(for: target) == .granted,
              case .value(let field) = await system.focusedField(in: target),
              field.hasCursor else { return }
        // Only fields with a cursor count: a focused button or list says nothing about the place of the text.
        memories[run]?.field = field
    }

    public func deliver(
        _ text: String, language: SpeechLanguage?, settings: DictationSettings, for run: RunID
    ) async -> DeliveryOutcome {
        let memory = memories[run] ?? Memory()
        var situation = await situation(for: memory, style: settings.insertion)

        if case .activateTargetThenInsert = situation.plan, let target = memory.target {
            await bringToFront(target)
            // Look at everything again: the app may have quit, or its cursor may be in another field.
            situation = await self.situation(for: memory, style: settings.insertion)
        }

        let failure: ClipboardReason
        switch situation.plan {
        case .clipboardOnly(let reason):
            failure = reason
        case .activateTargetThenInsert:
            failure = .targetNotReachable
        case .insert(let style):
            guard let place = situation.place else {
                failure = .targetNotReachable
                break
            }
            if let obstacle = situation.obstacle {
                failure = obstacle
                break
            }
            switch await insert(
                text, into: place, rememberedField: memory.field, style: style, plan: situation.plan,
                language: language, settings: settings
            ) {
            case .inserted: return .inserted
            case .failed(let reason):
                failure = reason
            }
        }

        let plain = InsertionDecision.text(
            text, context: nil, settings: settings, language: language, plan: .clipboardOnly(failure))
        lastText = plain
        return await leaveOnClipboard(plain) ? .onClipboard(failure) : .notDelivered
    }

    public func forget(_ run: RunID) {
        memories[run] = nil
    }

    // MARK: - Last text

    public func hasLastText() async -> Bool { lastText != nil }

    /// Puts the text of the latest delivery on the clipboard again, for the case that it got lost. Handled like
    /// every dictated text there: confidential, and on this Mac only. `false` if there is none, or if the
    /// clipboard cannot be written.
    public func copyLastText() async -> Bool {
        guard let lastText else { return false }
        return await leaveOnClipboard(lastText)
    }

    // MARK: - Facts

    private func situation(for memory: Memory, style: InsertionStyle) async -> Situation {
        let front = await system.frontmostApp()
        let place = memory.target ?? front
        let isInFront = place != nil && place == front
        let permission = await system.permission(for: place)

        var field = FieldComparison.unknown
        var obstacle: ClipboardReason?
        if permission == .granted, isInFront, let place {
            (field, obstacle) = await look(atFieldIn: place, remembered: memory.field)
        }

        var isRunning = isInFront
        if !isInFront, let target = memory.target {
            isRunning = await system.isRunning(target)
        }
        let plan = InsertionDecision.plan(for: InsertionFacts(
            permission: permission,
            targetKnown: memory.target != nil,
            targetRunning: isRunning,
            targetIsFrontmost: isInFront && memory.target != nil,
            field: field,
            style: style
        ))
        return Situation(plan: plan, place: place, obstacle: obstacle)
    }

    /// Compares the field with the cursor to the remembered one, and tells what forbids inserting there.
    /// Asks the app also when no field was remembered: the permission check is only a hint, and the answer
    /// to a real request is what counts.
    private func look(
        atFieldIn app: DesktopApp, remembered: FocusedField?
    ) async -> (field: FieldComparison, obstacle: ClipboardReason?) {
        switch await system.focusedField(in: app) {
        case .value(let now):
            if let remembered, !remembered.isSameField(as: now) { return (.different, .fieldChanged) }
            // Never into a password field, not even when the dictation started there.
            return (remembered == nil ? .unknown : .same, now.isSecure ? .insertionRejected : nil)
        case .unavailable: return (.unknown, nil)
        case .refused: return (.unknown, .insertionRejected)
        }
    }

    /// Returns when the app is in front, or when it did not get there in time.
    private func bringToFront(_ app: DesktopApp) async {
        await system.activate(app)
        for _ in 0..<timing.activationChecks {
            if await system.frontmostApp() == app { return }
            await wait(timing.activationInterval)
        }
    }

    // MARK: - Insertion

    private func insert(
        _ text: String, into app: DesktopApp, rememberedField: FocusedField?, style: InsertionStyle,
        plan: InsertionPlan, language: SpeechLanguage?, settings: DictationSettings
    ) async -> Attempt {
        var context: TextContext?
        if settings.adaptToContext {
            switch await system.textAroundCursor(in: app) {
            case .value(let surroundings): context = surroundings
            case .unavailable: break
            case .refused: return .failed(.insertionRejected)
            }
        }
        let fitted = InsertionDecision.text(text, context: context, settings: settings, language: language, plan: plan)
        lastText = fitted
        switch style {
        case .typing: return await type(fitted, into: app, rememberedField: rememberedField)
        case .paste: return await paste(fitted, into: app, rememberedField: rememberedField)
        }
    }

    // Keyboard input goes to whatever app is in front, and time has passed since the plan was made: reading
    // the surroundings and the clipboard can take a second. So look again: at the field once before the first
    // input, because the app has to answer that, and at the app in front right before every single input.

    private func type(
        _ text: String, into app: DesktopApp, rememberedField: FocusedField?
    ) async -> Attempt {
        if let obstacle = await look(atFieldIn: app, remembered: rememberedField).obstacle {
            return .failed(obstacle)
        }
        // No pause between the chunks: they arrive in order without one (see `TypingChunker`), and a pause
        // gives the user time to change the window halfway through.
        for chunk in TypingChunker.chunks(of: text) {
            guard await system.frontmostApp() == app else { return .failed(.targetNotReachable) }
            guard await system.type(chunk) else { return .failed(.insertionRejected) }
        }
        return .inserted
    }

    private func paste(
        _ text: String, into app: DesktopApp, rememberedField: FocusedField?
    ) async -> Attempt {
        // Pasting promises to give the previous content back. If it cannot be read, typing keeps
        // that promise: it leaves the clipboard alone. Typing also helps when the clipboard cannot be written.
        guard let previous = await system.clipboardContent(within: timing.clipboardBackup),
              let ours = await system.putOnClipboard(ClipboardEntry(text: text)) else {
            return await type(text, into: app, rememberedField: rememberedField)
        }
        if let obstacle = await look(atFieldIn: app, remembered: rememberedField).obstacle {
            return .failed(obstacle)
        }
        // The user copied something in the meantime: ⌘V would insert that.
        guard await system.clipboardChangeCount() == ours else {
            let attempt = await type(text, into: app, rememberedField: rememberedField)
            // Only has an effect when the clipboard did not answer and our text is still there.
            if case .inserted = attempt { await system.restoreClipboard(previous, ifStillAt: ours) }
            return attempt
        }
        guard await system.frontmostApp() == app else { return .failed(.targetNotReachable) }
        guard await system.sendPasteShortcut() else { return .failed(.insertionRejected) }

        await wait(timing.beforeClipboardRestore)
        await system.restoreClipboard(previous, ifStillAt: ours)
        return .inserted
    }

    /// `false` when the text could not be put there either.
    private func leaveOnClipboard(_ text: String) async -> Bool {
        // Writing fails when another program takes the clipboard at the same moment. The text has no
        // other place left, so try once more.
        for _ in 0..<2 {
            if await system.putOnClipboard(ClipboardEntry(text: text)) != nil { return true }
        }
        return false
    }

    /// Waits the full time even when the surrounding task is cancelled. A shortened wait would restore
    /// the clipboard before the other app has read the text.
    private func wait(_ seconds: TimeInterval) async {
        await Task { [sleep] in try? await sleep(seconds) }.value
    }
}
