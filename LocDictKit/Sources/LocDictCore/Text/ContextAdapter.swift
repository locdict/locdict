import Foundation

/// The text around the cursor (or around the selection) in the target field, at most 50 characters each side.
///
/// This is content of other programs: never log it.
public struct TextContext: Sendable, Equatable {
    /// Text to the left; empty at the start of the field.
    public var before: String
    /// Text to the right; empty at the end of the field.
    public var after: String

    public init(before: String, after: String) {
        self.before = before
        self.after = after
    }
}

/// Fits dictated text to the place where it will be inserted: capitalization of the first word,
/// spaces before and after, a final period that would double up.
///
/// Only the edges of the text change. The rules and the word lists are based on "InsertionFitter" from
/// Blitztext (https://github.com/cmagnussen/blitztext-app), MIT License,
/// Copyright (c) 2026 Blitztext contributors.
public enum ContextAdapter {
    /// `context == nil` means the surroundings could not be read: the text stays unchanged and gets a trailing space.
    ///
    /// Line breaks at the edges of the text were dictated and stay; other whitespace there is replaced by
    /// what the context needs. Text without any visible character is returned as it is.
    public static func adapt(_ text: String, to context: TextContext?, language: SpeechLanguage?) -> String {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }),
              let last = text.lastIndex(where: { !$0.isWhitespace }) else { return text }
        guard let context else { return text + " " }

        let leadingBreaks = text[..<first].filter(\.isNewline)
        let trailingBreaks = text[text.index(after: last)...].filter(\.isNewline)
        // From here on, dictated line breaks count as part of the surroundings.
        let before = context.before + leadingBreaks
        let after = trailingBreaks + context.after

        var body = String(text[first...last])
        if startsSentence(after: before) {
            body = capitalizingFirstWord(body)
        } else if continuesSentence(after: before) {
            body = lowercasingFunctionWord(body, language: language)
        }
        if needsSpace(between: before, and: body) {
            body = " " + body
        }
        if periodIsRedundant(in: body, before: after) {
            body.removeLast()
        }
        if trailingBreaks.isEmpty, needsSpace(before: after) {
            body += " "
        }
        return leadingBreaks + body + trailingBreaks
    }

    // MARK: - Position in the sentence

    private static func startsSentence(after before: String) -> Bool {
        guard let last = lastCharacterIgnoringSpaces(before) else { return true }
        return last.isNewline || ".!?…".contains(last)
    }

    /// Neither this nor `startsSentence` holds after a colon, a bracket or a quotation mark:
    /// there the text keeps the case the engine gave it.
    private static func continuesSentence(after before: String) -> Bool {
        guard let last = lastCharacterIgnoringSpaces(before) else { return false }
        return last.isLetter || last.isNumber || ",;-–".contains(last)
    }

    private static func lastCharacterIgnoringSpaces(_ text: String) -> Character? {
        text.last { !isSpace($0) }
    }

    /// Whitespace within a line, including the no-break space.
    private static func isSpace(_ character: Character) -> Bool {
        character.isWhitespace && !character.isNewline
    }

    // MARK: - Spaces

    private static func needsSpace(between before: String, and text: String) -> Bool {
        guard let previous = before.last, !previous.isWhitespace, let first = text.first else { return false }
        if ",.;:!?)]}…".contains(first) || "([{„‚@#_".contains(previous) { return false }

        let standsAlone = before.dropLast().last.map { $0.isWhitespace || "([{".contains($0) } ?? true
        // "good - and" has a dash; in "e-" and "and/" the next word belongs to the stroke.
        if "-/–".contains(previous) { return standsAlone }
        // A quotation mark with nothing before it opens a quotation; otherwise it closes one.
        if "\"'“‘«»".contains(previous) { return !standsAlone }
        return true
    }

    private static func needsSpace(before after: String) -> Bool {
        // At the end of the field the space separates this dictation from the next one.
        guard let next = after.first else { return true }
        // A line break counts like the end: empty rich text fields in web apps report one behind the cursor.
        return next.isNewline || next.isLetter || next.isNumber || "„(".contains(next)
    }

    // MARK: - Final period

    private static func periodIsRedundant(in text: String, before after: String) -> Bool {
        guard text.hasSuffix("."), let next = after.first else { return false }
        if ".,;:!?".contains(next) { return true }
        // The sentence goes on in the same line. Short last words may be abbreviations ("etc.") and keep the period.
        let continuesInLowercase = after.first { !isSpace($0) }?.isLowercase ?? false
        return continuesInLowercase && text.dropLast().reversed().prefix(while: \.isLetter).count >= 4
    }

    // MARK: - Capitalization

    /// Names with a capital letter inside ("iPhone", "eBay") stay as they are.
    private static func capitalizingFirstWord(_ text: String) -> String {
        guard let first = text.first, first.isLowercase,
              !text.prefix(while: { !$0.isWhitespace }).contains(where: \.isUppercase) else { return text }
        return first.uppercased() + text.dropFirst()
    }

    /// Only known function words become lowercase: German nouns, names and forms whose meaning depends on
    /// the capital letter ("Sie", "Ihr", "I") must not.
    private static func lowercasingFunctionWord(_ text: String, language: SpeechLanguage?) -> String {
        let word = text.prefix(while: \.isLetter)
        guard let first = word.first, first.isUppercase, word.dropFirst().allSatisfy(\.isLowercase),
              isFunctionWord(word.lowercased(), in: language) else { return text }
        // "A4", "A-minor", "Ich-Form": the letters are only a part of a longer term.
        if let next = text.dropFirst(word.count).first, next.isNumber || "-/".contains(next) { return text }
        return first.lowercased() + text.dropFirst()
    }

    private static func isFunctionWord(_ word: String, in language: SpeechLanguage?) -> Bool {
        switch language {
        case nil: germanFunctionWords.contains(word) || englishFunctionWords.contains(word)
        case .german: germanFunctionWords.contains(word)
        case .english: englishFunctionWords.contains(word)
        default: false
        }
    }

    private static let germanFunctionWords = words("""
        der die das des dem den dies diese diesem diesen dieser dieses
        ein eine einem einen einer eines kein keine
        ich du er es wir uns man wer was
        mein meine dein deine unser unsere
        am an auf aus bei bis durch für gegen im in ins mit nach ohne statt um unter vom von vor zu zum zur
        aber als also dass denn doch falls ob oder sowie und weil wenn wie
        bin ist sind war
        auch außerdem bitte da dabei dafür damit danach dann darum deshalb eigentlich etwa gerade gern gerne
        heute hier ja jetzt natürlich nicht noch nun nur schon sehr so sonst trotzdem vielleicht wo zwar
        """)

    private static let englishFunctionWords = words("""
        a the that these this those
        it its my our they we what which who you your
        about after as at by for from of on to with
        also and because but if just maybe not or than then there when where while
        are be is
        """)

    private static func words(_ list: String) -> Set<String> {
        Set(list.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}
