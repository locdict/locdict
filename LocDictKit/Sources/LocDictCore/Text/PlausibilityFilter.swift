import Foundation

/// Decides whether recognized text is a real result or noise.
///
/// On near silence speech models tend to return lone punctuation or to invent a whole sentence.
public enum PlausibilityFilter {
    /// Recordings shorter than this cannot contain a long text.
    static let shortRecording: TimeInterval = 0.6
    /// From this many words on, the text of a short recording counts as invented.
    static let tooManyWords = 5
    /// From this many characters on, the text of a short recording counts as invented.
    static let tooManyCharacters = 32

    /// `audioDuration` is the length of the recording itself, without any silence added for the engine.
    public static func isPlausible(text: String, audioDuration: TimeInterval) -> Bool {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        guard audioDuration < shortRecording else { return true }
        let words = text.split(whereSeparator: \.isWhitespace).count
        let characters = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        return words < tooManyWords && characters < tooManyCharacters
    }
}
