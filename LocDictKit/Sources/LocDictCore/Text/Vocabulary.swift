import Foundation

/// One entry of the user's word list: what the engine tends to write, and what it should be.
public struct VocabularyRule: Sendable, Equatable {
    public var spoken: String
    public var written: String

    public init(spoken: String, written: String) {
        self.spoken = spoken
        self.written = written
    }
}

/// The user's word list. File format: one rule per line, "WRONG => RIGHT"; lines starting with "#" are comments.
public struct Vocabulary: Sendable, Equatable {
    public var rules: [VocabularyRule]

    public init(rules: [VocabularyRule] = []) {
        self.rules = rules
    }

    /// Reads the contents of a word list file. Lines that are not a valid rule are skipped;
    /// `malformedLines(in:)` finds them.
    public init(parsing contents: String) {
        rules = Self.entries(in: contents).compactMap { entry in
            if case .rule(let rule) = entry { rule } else { nil }
        }
    }

    /// The lines that are neither empty nor a comment nor a valid rule, so that a typing mistake
    /// ("0>" instead of "=>") can be pointed out. These are the user's words: never log them.
    public static func malformedLines(in contents: String) -> [String] {
        entries(in: contents).compactMap { entry in
            if case .malformed(let line) = entry { line } else { nil }
        }
    }

    /// Replaces every whole-word occurrence of a rule's spoken form, ignoring case.
    ///
    /// Rules run one after the other, longest spoken form first, each on the result of the previous one.
    /// So a phrase wins over a word it contains, and a shorter rule may refine what a longer one wrote.
    /// Rules of equal length run in list order.
    public func apply(to text: String) -> String {
        guard !text.isEmpty else { return text }
        let ordered = rules.enumerated().sorted { left, right in
            let (leftLength, rightLength) = (left.element.spoken.count, right.element.spoken.count)
            return leftLength == rightLength ? left.offset < right.offset : leftLength > rightLength
        }
        return ordered.reduce(text) { Self.replace(with: $1.element, in: $0) }
    }

    /// The text of a word list file, and how it was stored. Lists come from many editors: with a
    /// byte order mark (Excel, older Windows editors) or as UTF-16 (TextEdit offers it).
    ///
    /// - Parameter foreign: The file is a list that is read in from elsewhere, not the user's
    ///   own one. Only then is the Windows code page tried, and `nil` returned if that fails too.
    public static func text(of file: Data, foreign: Bool = false) -> (text: String, encoding: String.Encoding)? {
        func read(_ encoding: String.Encoding, skipping mark: Int = 0) -> (text: String, encoding: String.Encoding)? {
            String(data: Data(file.dropFirst(mark)), encoding: encoding).map { ($0, encoding) }
        }
        if file.starts(with: [0xEF, 0xBB, 0xBF]) { return read(.utf8, skipping: 3) }
        if file.starts(with: [0xFF, 0xFE]) { return read(.utf16LittleEndian, skipping: 2) }
        if file.starts(with: [0xFE, 0xFF]) { return read(.utf16BigEndian, skipping: 2) }
        if let text = read(.utf8) { return text }
        // Not valid UTF-8, and nothing in a file says which encoding it has instead. So there
        // is no guessing, only two plain rules. The user's own list is UTF-8: a damaged place
        // costs the line it is in, which then counts as not understood. A list from elsewhere
        // comes from Windows.
        guard foreign else { return (String(decoding: file, as: UTF8.self), .utf8) }
        return read(.windowsCP1252)
    }

    /// The line to append to the user's file for a new rule.
    ///
    /// Append it as it is. It brings its own line breaks, because the user's file may not end with one.
    /// Empty when the rule cannot be expressed in the file format: one side is empty, contains a line break
    /// or "=>", or the spoken form starts with "#".
    public static func line(for rule: VocabularyRule) -> String {
        let trimmed = VocabularyRule(spoken: trim(rule.spoken), written: trim(rule.written))
        let line = "\n\(trimmed.spoken) => \(trimmed.written)\n"
        return Vocabulary(parsing: line).rules == [trimmed] ? line : ""
    }

    /// The written forms, for engines that accept vocabulary hints: each one once, in list order.
    public var hints: [String] {
        var seen: Set<String> = []
        return rules.map(\.written).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: - File format

    private enum Entry {
        case rule(VocabularyRule)
        case malformed(String)
    }

    private static func entries(in contents: String) -> [Entry] {
        // `isNewline` also covers Windows line endings: "\r\n" is a single Character in Swift.
        contents.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = trim(rawLine)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            // A place that could not be read: such a rule would put its mark into every dictation.
            guard !line.contains("\u{FFFD}") else { return .malformed(line) }
            let sides = line.components(separatedBy: "=>").map(trim)
            guard sides.count == 2, !sides.contains("") else { return .malformed(line) }
            return .rule(VocabularyRule(spoken: sides[0], written: sides[1]))
        }
    }

    private static func trim(_ text: some StringProtocol) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Replacing

    private static func replace(with rule: VocabularyRule, in text: String) -> String {
        guard !trim(rule.spoken).isEmpty else { return text }
        // Not "\b": a spoken form may itself begin or end with a symbol ("C++"), where "\b" does not match.
        // Ignoring case is limited to the spoken form: applied to the letter classes as well, it makes
        // building the expression about three times slower, and that happens for every rule in every dictation.
        let pattern = #"(?<![\p{L}\p{N}])(?i:"#
            + NSRegularExpression.escapedPattern(for: rule.spoken)
            + #")(?![\p{L}\p{N}])"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        return expression.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: NSRegularExpression.escapedTemplate(for: rule.written)
        )
    }
}
