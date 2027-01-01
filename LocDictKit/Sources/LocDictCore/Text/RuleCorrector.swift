import Foundation

/// How much the fixed rules may change recognized text.
public enum CorrectionLevel: String, Sendable, Codable, CaseIterable {
    /// The text stays exactly as recognized.
    case off
    /// Clean up spaces, capitalize the first letter, add a final period.
    case corrected
    /// Additionally capitalize after sentence ends and turn a spoken "new line" or
    /// "new paragraph" into a line break.
    case tidy
}

/// Fixed rules that change the form of a dictation, never its wording.
///
/// In doubt a rule leaves the text as it was recognized. That is why spoken punctuation such as
/// "period" is not replaced: it would destroy real words.
public struct RuleCorrector: Sendable {
    private let level: CorrectionLevel
    private let language: SpeechLanguage?

    /// `language` selects which spoken commands are understood. German and English have their own;
    /// `nil` (unknown) and all other languages accept both.
    public init(level: CorrectionLevel, language: SpeechLanguage?) {
        self.level = level
        self.language = language
    }

    public func correct(_ text: String) -> String {
        guard level != .off else { return text }
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return text }

        result = collapseSpaces(result)
        if level == .tidy { result = replaceLineBreakCommands(result) }
        result = removeSpacesBeforePunctuation(result)
        if level == .tidy { result = capitalizeAfterSentenceEnds(result) }
        result = capitalizeStart(result)
        return addFinalPeriod(result)
    }

    // MARK: - Spaces

    /// Several spaces or tabs become one space. Line breaks stay.
    private func collapseSpaces(_ text: String) -> String {
        text.replacing(pattern: #"[ \t]{2,}"#, with: " ")
    }

    /// "Hello , world" becomes "Hello, world". A period or colon that starts a word stays where it
    /// is, as in "the .gitignore file".
    private func removeSpacesBeforePunctuation(_ text: String) -> String {
        text.replacing(pattern: #"\h+(?=[,;!?]|[.:](?![\p{L}\p{N}]))"#, with: "")
    }

    // MARK: - Spoken commands

    private static let germanCommands = ["neue zeile", "neuer absatz"]
    private static let englishCommands = ["new line", "new paragraph"]

    private var commands: [String] {
        switch language {
        case .german: Self.germanCommands
        case .english: Self.englishCommands
        default: Self.germanCommands + Self.englishCommands
        }
    }

    /// Replaces each command by one line break.
    ///
    /// Punctuation right after a command belongs to the command ("First part. New line. Second
    /// part.") and disappears with it. After an article the words are ordinary speech ("a new line
    /// of products") and stay.
    private func replaceLineBreakCommands(_ text: String) -> String {
        let command = commands.joined(separator: "|")
        return text.replacing(
            pattern: #"\h*(?<!\b(?:a|the|ein|eine|die)\h)\b(?:\#(command))\b(?:\h*[.,;:!?…]+(?!\S))?\h*"#,
            with: "\n"
        )
    }

    // MARK: - Capital letters

    private func capitalizeStart(_ text: String) -> String {
        guard let start = text.firstIndex(where: { !$0.isWhitespace }) else { return text }
        return text[..<start] + capitalized(text[start...])
    }

    private func capitalizeAfterSentenceEnds(_ text: String) -> String {
        var result = ""
        var previousWord: Substring = ""
        var rest = text[...]
        while !rest.isEmpty {
            let space = rest.prefix(while: \.isWhitespace)
            rest = rest[space.endIndex...]
            let word = rest.prefix { !$0.isWhitespace }
            rest = rest[word.endIndex...]
            result += space
            result += Self.endsSentence(previousWord) ? capitalized(word) : String(word)
            previousWord = word
        }
        return result
    }

    /// Abbreviations that are usually followed by more of the same sentence.
    private static let abbreviations: Set<String> = [
        "bzw", "ca", "etc", "evtl", "ggf", "inkl", "nr", "sog", "usw", "vgl",
        "approx", "dr", "mr", "mrs", "ms", "prof", "vs",
    ]

    /// Whether the punctuation at the end of `word` closes a sentence. A period does not after a
    /// digit ("3. "), a single letter ("z. B. ", "e.g. "), an abbreviation or another period.
    static func endsSentence(_ word: Substring) -> Bool {
        guard let mark = word.last else { return false }
        if mark == "!" || mark == "?" { return true }
        guard mark == ".", let before = word.dropLast().last, !before.isNumber, before != "." else {
            return false
        }
        let lastLetters = String(word.dropLast().reversed().prefix(while: \.isLetter).reversed())
        return lastLetters.count != 1 && !Self.abbreviations.contains(lastLetters.lowercased())
    }

    /// Capitalizes the first letter. Names with a capital inside ("iPhone", "macOS") stay as they are.
    private func capitalized(_ text: Substring) -> String {
        let word = text.prefix(while: \.isLetter)
        guard let first = word.first, first.isLowercase, !word.contains(where: \.isUppercase) else {
            return String(text)
        }
        return first.uppercased() + text.dropFirst()
    }

    // MARK: - Final period

    /// Adds a period unless the text already ends with punctuation, possibly inside closing quotes
    /// or brackets. Line breaks at the end stay behind the period.
    private func addFinalPeriod(_ text: String) -> String {
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return text }
        let visible = text[...last]
        let ending = visible.last { !#""'“”‘’«»)]"#.contains($0) }
        if let ending, ".!?…:;,".contains(ending) { return text }
        return visible + "." + text[text.index(after: last)...]
    }
}

private extension String {
    /// Replaces every match of a regular expression, ignoring case.
    func replacing(pattern: String, with replacement: String) -> String {
        replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
    }
}
