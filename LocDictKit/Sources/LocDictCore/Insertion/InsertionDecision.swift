import Foundation

/// Whether the system lets the app insert text into other apps.
public enum InsertionPermission: Sendable, Equatable {
    case granted, denied
}

/// The field with the cursor now, compared with the one at the end of the dictation.
public enum FieldComparison: Sendable, Equatable {
    case same, different
    /// No field was remembered, or the field cannot be read now. Many apps do not tell.
    case unknown
}

/// What is known when a finished text is about to be delivered.
public struct InsertionFacts: Sendable, Equatable {
    public var permission: InsertionPermission
    /// An app was in front when the dictation started. That app is the target.
    public var targetKnown: Bool
    public var targetRunning: Bool
    public var targetIsFrontmost: Bool
    public var field: FieldComparison
    public var style: InsertionStyle

    public init(
        permission: InsertionPermission,
        targetKnown: Bool,
        targetRunning: Bool,
        targetIsFrontmost: Bool,
        field: FieldComparison,
        style: InsertionStyle
    ) {
        self.permission = permission
        self.targetKnown = targetKnown
        self.targetRunning = targetRunning
        self.targetIsFrontmost = targetIsFrontmost
        self.field = field
        self.style = style
    }
}

/// What to do with a finished text.
public enum InsertionPlan: Sendable, Equatable {
    /// Insert at the cursor.
    case insert(InsertionStyle)
    /// Bring the target app to the front, wait briefly until it is there, then insert.
    /// If it does not get there, the text goes to the clipboard.
    case activateTargetThenInsert(InsertionStyle)
    case clipboardOnly(ClipboardReason)
}

/// Decides where a finished text goes. Recognition can take seconds, and the user may have moved on:
/// the text must neither end up in the wrong place nor get lost.
public enum InsertionDecision {
    public static func plan(for facts: InsertionFacts) -> InsertionPlan {
        // Checked first, so that no window comes to the front for nothing.
        guard facts.permission == .granted else { return .clipboardOnly(.permissionMissing) }

        // Without a known target there is no app to return to: the text goes where the cursor is.
        if facts.targetIsFrontmost || !facts.targetKnown {
            // An unknown field must not prevent the insertion; only a field known to be another one does.
            return facts.field == .different ? .clipboardOnly(.fieldChanged) : .insert(facts.style)
        }
        // While another app is in front, the field comparison says nothing about the target app.
        return facts.targetRunning ? .activateTargetThenInsert(facts.style) : .clipboardOnly(.targetGone)
    }

    /// The text as it is handed over: fitted to the surroundings when that is switched on and possible,
    /// otherwise unchanged and with a space that separates it from the next dictation.
    ///
    /// `context` must be read right before the insertion, for `activateTargetThenInsert` after the
    /// target app has come to the front.
    public static func text(
        _ text: String,
        context: TextContext?,
        settings: DictationSettings,
        language: SpeechLanguage?,
        plan: InsertionPlan
    ) -> String {
        if case .clipboardOnly = plan {
            // The user pastes it later, possibly somewhere else.
            return unfitted(text)
        }
        guard settings.adaptToContext, let context else { return unfitted(text) }
        return ContextAdapter.adapt(text, to: context, language: language)
    }

    private static func unfitted(_ text: String) -> String {
        // After a line break the space would be the first character of the next line.
        if text.last?.isNewline == true { return text }
        return ContextAdapter.adapt(text, to: nil, language: nil)
    }
}
