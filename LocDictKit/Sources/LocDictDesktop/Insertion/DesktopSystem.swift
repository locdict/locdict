import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LocDictCore
import Synchronization

// MARK: - What the delivery needs from the system

/// A running app.
struct DesktopApp: Sendable, Equatable {
    var processID: pid_t
    var bundleID: String?
}

/// The answer of another app to a question about its content.
enum AccessReading<Value: Sendable>: Sendable {
    case value(Value)
    /// The app does not tell, or did not answer in time. Common, and no reason not to insert.
    case unavailable
    /// The system does not let us ask this app. It will not accept text from us either.
    case refused
}

/// Everything about the desktop that text insertion touches. Tests replace it, so that no test types,
/// uses the clipboard or moves a window.
///
/// No call takes longer than about a second.
protocol DesktopSystem: Sendable {
    func frontmostApp() async -> DesktopApp?
    func isRunning(_ app: DesktopApp) async -> Bool
    /// Asks the system to bring the app to the front. Takes effect later, or not at all.
    func activate(_ app: DesktopApp) async

    /// Whether text may be inserted into `app`; `nil` asks about all apps. Reads the state only and
    /// never shows a dialog. Must not be cached: the user can change it at any time.
    func permission(for app: DesktopApp?) async -> InsertionPermission
    func focusedField(in app: DesktopApp) async -> AccessReading<FocusedField>
    /// Never answers for a password field.
    func textAroundCursor(in app: DesktopApp) async -> AccessReading<TextContext>

    /// Types one chunk of text as keyboard input. `false`: the system did not take it.
    func type(_ chunk: String) async -> Bool
    /// Presses ⌘V. `false`: the system did not take it.
    func sendPasteShortcut() async -> Bool

    /// Everything on the clipboard, or `nil` if it cannot be read in time or changes meanwhile.
    func clipboardContent(within seconds: TimeInterval) async -> ClipboardContent?
    /// Replaces the clipboard content. Returns the new change count, `nil` if it did not work.
    func putOnClipboard(_ entry: ClipboardEntry) async -> Int?
    /// Another number means that somebody replaced the content. `nil`: the clipboard does not answer.
    func clipboardChangeCount() async -> Int?
    /// Does nothing if the change count is another one by now: then somebody copied something, and that stays.
    func restoreClipboard(_ content: ClipboardContent, ifStillAt changeCount: Int) async
}

// MARK: - Fields

/// The element that has the keyboard focus.
struct FocusedField: Sendable {
    /// The accessibility object of the element.
    ///
    /// `@unchecked`: the reference is immutable and only ever compared here; Core Foundation
    /// allows that from any thread.
    struct Identity: @unchecked Sendable, Equatable {
        let object: CFTypeRef

        static func == (left: Identity, right: Identity) -> Bool {
            CFEqual(left.object, right.object)
        }
    }

    var identity: Identity
    var role: String?
    /// Place on the screen.
    var position: CGPoint?
    /// It is a text field and tells where the cursor is.
    var hasCursor = false
    /// A password field. Nothing else is read from it.
    var isSecure = false

    /// Some apps rebuild their accessibility objects all the time. An element of the same kind at the
    /// same place therefore counts as the same field.
    func isSameField(as other: FocusedField) -> Bool {
        guard isSecure == other.isSecure else { return false }
        if identity == other.identity { return true }
        guard let role, let position, let otherRole = other.role, let otherPosition = other.position else { return false }
        return role == otherRole && position == otherPosition
    }
}

extension TextContext {
    /// Characters needed on each side of the cursor, in UTF-16 code units.
    static let reach = 50

    /// Cuts the surroundings of the selection out of the whole text of a field. `selection` counts in UTF-16
    /// code units, as the accessibility interface does. A character at the outer edge is left out rather
    /// than cut in half. `nil` if the selection does not lie within the text.
    init?(around selection: CFRange, in text: String) {
        let text = text as NSString
        guard selection.location >= 0, selection.length >= 0,
              selection.location <= text.length,
              selection.length <= text.length - selection.location else { return nil }
        let selectionEnd = selection.location + selection.length

        var start = max(0, selection.location - Self.reach)
        if start > 0, start < selection.location {
            let character = text.rangeOfComposedCharacterSequence(at: start)
            if character.location < start { start = min(NSMaxRange(character), selection.location) }
        }
        var end = min(text.length, selectionEnd + Self.reach)
        if end < text.length, end > selectionEnd {
            end = max(text.rangeOfComposedCharacterSequence(at: end).location, selectionEnd)
        }
        self.init(
            before: text.substring(with: NSRange(location: start, length: selection.location - start)),
            after: text.substring(with: NSRange(location: selectionEnd, length: end - selectionEnd))
        )
    }
}

// MARK: - Clipboard

/// Dictated text on its way to the clipboard. It is always marked as confidential and stays on this Mac.
struct ClipboardEntry: Sendable, Equatable {
    var text: String

    /// Clipboard managers do not record entries of this type (convention of nspasteboard.org).
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// Keeps the entry off the user's other devices (Universal Clipboard).
    static let options: NSPasteboard.ContentsOptions = .currentHostOnly

    func item() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString(text, forType: Self.concealed)
        return item
    }
}

/// A copy of what the user had on the clipboard, in every format it was offered in.
struct ClipboardContent: Sendable, Equatable {
    struct Representation: Sendable, Equatable {
        var type: String
        var data: Data
    }

    /// The representations of each item. No items: the clipboard was empty.
    var items: [[Representation]]

    /// Copies one item. `nil` if nothing it offers is delivered: restoring "nothing" would delete the content.
    static func copy(of item: NSPasteboardItem) -> [Representation]? {
        var isDelivered = item.types.isEmpty
        let copy = item.types.compactMap { type -> Representation? in
            let data = item.data(forType: type)
            // Marks such as "confidential" (convention of nspasteboard.org) count by being offered. Some apps
            // never deliver data for them.
            if type.rawValue.hasPrefix("org.nspasteboard.") {
                return Representation(type: type.rawValue, data: data ?? Data())
            }
            // Any other format without data is left out. No other app would get it either.
            guard let data else { return nil }
            isDelivered = true
            return Representation(type: type.rawValue, data: data)
        }
        return isDelivered ? copy : nil
    }

    func pasteboardItems() -> [NSPasteboardItem] {
        items.map { representations in
            let item = NSPasteboardItem()
            for representation in representations {
                item.setData(representation.data, forType: NSPasteboard.PasteboardType(representation.type))
            }
            return item
        }
    }

    /// The clipboard does not tell whether its content was meant for this Mac only. Confidential content, for
    /// example a dictation that was left there, is therefore always put back that way.
    var options: NSPasteboard.ContentsOptions {
        let isConfidential = items.joined().contains { $0.type == ClipboardEntry.concealed.rawValue }
        return isConfidential ? ClipboardEntry.options : []
    }
}

// MARK: - The real desktop

struct LiveDesktopSystem: DesktopSystem {
    private let accessibility = AccessibilityReader()

    // MARK: Apps

    // On the main actor, because AppKit updates this information in the main run loop.

    @MainActor func frontmostApp() -> DesktopApp? {
        NSWorkspace.shared.frontmostApplication.map(DesktopApp.init)
    }

    @MainActor func isRunning(_ app: DesktopApp) -> Bool {
        running(app) != nil
    }

    @MainActor func activate(_ app: DesktopApp) {
        running(app)?.activate()
    }

    @MainActor private func running(_ app: DesktopApp) -> NSRunningApplication? {
        // The comparison rules out another app that got the same process number.
        guard let found = NSRunningApplication(processIdentifier: app.processID),
              !found.isTerminated, DesktopApp(found) == app else { return nil }
        return found
    }

    // MARK: Permission and fields

    func permission(for app: DesktopApp?) async -> InsertionPermission {
        await accessibility.permission(for: app)
    }

    func focusedField(in app: DesktopApp) async -> AccessReading<FocusedField> {
        await accessibility.focusedField(in: app)
    }

    func textAroundCursor(in app: DesktopApp) async -> AccessReading<TextContext> {
        await accessibility.textAroundCursor(in: app)
    }

    // MARK: Keyboard

    func type(_ chunk: String) async -> Bool {
        // The text travels in the event itself; the key code has no meaning. The modifier keys are cleared,
        // because otherwise a key the user is holding would turn the text into a shortcut.
        let units = Array(chunk.utf16)
        return pressKey(0, flags: []) { event in
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
    }

    func sendPasteShortcut() async -> Bool {
        pressKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand) { _ in }
    }

    private func pressKey(_ key: CGKeyCode, flags: CGEventFlags, prepare: (CGEvent) -> Void) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        // Create both before sending one: a key that goes down must also come up.
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            prepare(event)
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    // MARK: Clipboard

    /// Writing is quick; this is only a safeguard.
    private static let clipboardLimit: TimeInterval = 1

    func clipboardContent(within seconds: TimeInterval) async -> ClipboardContent? {
        await limited(to: seconds) { _ in
            let pasteboard = NSPasteboard.general
            // Nothing readable is not the same as nothing there.
            guard pasteboard.accessBehavior != .alwaysDeny else { return nil }
            let changeCount = pasteboard.changeCount
            // An empty clipboard has an empty list of items; `nil` is an error.
            guard let items = pasteboard.pasteboardItems else { return nil }
            var content = ClipboardContent(items: [])
            for item in items {
                guard let copy = ClipboardContent.copy(of: item) else { return nil }
                content.items.append(copy)
            }
            // Somebody copied something while we were reading: this copy is out of date already.
            return pasteboard.changeCount == changeCount ? content : nil
        }
    }

    func putOnClipboard(_ entry: ClipboardEntry) async -> Int? {
        await limited(to: Self.clipboardLimit) { isStillWanted in
            let pasteboard = NSPasteboard.general
            let item = entry.item()
            // If the clipboard hangs, let it be here, at a question that changes nothing.
            _ = pasteboard.changeCount
            // Otherwise this write counts as failed by now, and the clipboard may hold something newer.
            guard isStillWanted() else { return nil }
            pasteboard.prepareForNewContents(with: ClipboardEntry.options)
            guard pasteboard.writeObjects([item]) else { return nil }
            return pasteboard.changeCount
        }
    }

    func clipboardChangeCount() async -> Int? {
        await limited(to: Self.clipboardLimit) { _ in NSPasteboard.general.changeCount }
    }

    func restoreClipboard(_ content: ClipboardContent, ifStillAt changeCount: Int) async {
        _ = await limited(to: Self.clipboardLimit) { _ in
            let pasteboard = NSPasteboard.general
            // Checked here and not by the caller, so that it also holds for a write that was held up. A late one
            // is still welcome then: it gives the user's content back.
            guard pasteboard.changeCount == changeCount else { return false }
            pasteboard.prepareForNewContents(with: content.options)
            let items = content.pasteboardItems()
            return items.isEmpty || pasteboard.writeObjects(items)
        }
    }
}

/// Runs blocking work in the background and gives up waiting after `seconds`. Reading the clipboard can block for
/// as long as the app that offers the data takes to produce it.
///
/// Calls do not wait for each other, so one that never returns costs nothing but itself. Work that has not begun
/// when the time is up is skipped. Work that has begun cannot be stopped; before it changes anything it can ask
/// the closure it is given whether somebody is still waiting.
func limited<Value: Sendable>(
    to seconds: TimeInterval, on queue: DispatchQueue = .global(qos: .userInitiated),
    _ work: @escaping @Sendable (_ isStillWanted: () -> Bool) -> Value?
) async -> Value? {
    await withCheckedContinuation { continuation in
        let answer = FirstAnswer(continuation)
        queue.async {
            guard answer.isAwaited else { return }
            answer.give(work { answer.isAwaited })
        }
        // Not on a dispatch queue: hanging work may hold every thread the system gives to those.
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            answer.give(nil)
        }
    }
}

extension DesktopApp {
    fileprivate init(_ app: NSRunningApplication) {
        self.init(processID: app.processIdentifier, bundleID: app.bundleIdentifier)
    }
}

/// Passes on the first answer and ignores later ones.
private final class FirstAnswer<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value?, Never>?>

    init(_ continuation: CheckedContinuation<Value?, Never>) {
        self.continuation = Mutex(continuation)
    }

    var isAwaited: Bool { continuation.withLock { $0 != nil } }

    func give(_ value: Value?) {
        let waiting = continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}

// MARK: - Accessibility

/// Asks other apps about their fields. These questions block until the app answers, so they have a queue
/// of their own and a short limit each.
private actor AccessibilityReader {
    private enum Failure: Error {
        case refused, noAnswer
    }

    /// Longest wait for one answer, in seconds.
    private static let answerLimit: Float = 0.12

    private let queue = DispatchSerialQueue(label: "LocDict.accessibility", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    // MARK: Permission

    func permission(for app: DesktopApp?) -> InsertionPermission {
        // From macOS 27.3 on this is already true when a single other app is allowed.
        guard AXIsProcessTrusted() else { return .denied }
        guard let query = SystemPermissionReader.allAppsQuery else { return .granted }
        let options = [query.key: app?.bundleID ?? query.value] as CFDictionary
        return AXIsProcessTrustedWithOptions(options) ? .granted : .denied
    }

    // MARK: Questions

    func focusedField(in app: DesktopApp) -> AccessReading<FocusedField> {
        reading {
            guard let element = try focusedElement(of: app) else { return nil }
            var field = FocusedField(identity: .init(object: element))
            field.isSecure = try isSecure(element)
            if field.isSecure { return field }
            // Missing details are no reason to give up: the element itself can still be compared.
            field.role = try detail { try attribute(kAXRoleAttribute, of: element) as? String }
            field.position = try detail { try position(of: element) }
            field.hasCursor = try detail { try selection(in: element) } != nil
            return field
        }
    }

    /// `nil` also when the app does not answer. A refusal is passed on: it counts, whatever the question was.
    private func detail<Value>(_ question: () throws -> Value?) throws -> Value? {
        do {
            return try question()
        } catch Failure.noAnswer {
            return nil
        }
    }

    func textAroundCursor(in app: DesktopApp) -> AccessReading<TextContext> {
        reading {
            // The check for a password field comes before anything is read.
            guard let element = try focusedElement(of: app), try !isSecure(element),
                  let selection = try selection(in: element),
                  let text = try attribute(kAXValueAttribute, of: element) as? String else { return nil }
            return TextContext(around: selection, in: text)
        }
    }

    private func reading<Value>(_ questions: () throws -> Value?) -> AccessReading<Value> {
        do {
            return try questions().map { .value($0) } ?? .unavailable
        } catch Failure.refused {
            return .refused
        } catch {
            return .unavailable
        }
    }

    private func focusedElement(of app: DesktopApp) throws -> AXUIElement? {
        let application = AXUIElementCreateApplication(app.processID)
        AXUIElementSetMessagingTimeout(application, Self.answerLimit)
        guard let found = try attribute(kAXFocusedUIElementAttribute, of: application),
              CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        let element = found as! AXUIElement
        AXUIElementSetMessagingTimeout(element, Self.answerLimit)
        return element
    }

    /// Password fields of native apps and of web pages have the same subrole. Most other fields have none.
    /// Throws when the app does not answer: then it might be one.
    private func isSecure(_ element: AXUIElement) throws -> Bool {
        try attribute(kAXSubroleAttribute, of: element) as? String == kAXSecureTextFieldSubrole
    }

    private func selection(in element: AXUIElement) throws -> CFRange? {
        var range = CFRange()
        guard let value = try attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    private func position(of element: AXUIElement) throws -> CGPoint? {
        var point = CGPoint.zero
        guard let value = try attribute(kAXPositionAttribute, of: element),
              CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    /// `nil`: the element does not have this attribute.
    private func attribute(_ name: String, of element: AXUIElement) throws -> CFTypeRef? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        case .apiDisabled: throw Failure.refused
        default: throw Failure.noAnswer
        }
    }
}
