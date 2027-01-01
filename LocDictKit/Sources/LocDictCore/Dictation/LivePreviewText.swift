import Foundation

/// The text of a running dictation as the preview shows it: the sentences that are settled, and
/// the sentence that is still growing.
public struct LivePreviewText: Sendable, Equatable {
    /// Sentences that are followed by more words.
    public var finished: String
    /// The sentence the user is speaking. It may still change.
    public var running: String

    public init(finished: String, running: String = "") {
        self.finished = finished
        self.running = running
    }

    /// Everything, as one text.
    public var whole: String { finished + running }

    /// Splits `text` behind the last end of a sentence that is followed by more words.
    ///
    /// The speech models close whatever they have heard with a period, so punctuation at the very
    /// end says nothing yet. What ends a sentence is decided as in the correction rules: not a
    /// period after a digit, a single letter or an abbreviation, and not a line break alone.
    public init(splitting text: String) {
        let words = text.split(whereSeparator: \.isWhitespace)
        for index in words.indices.dropLast().reversed() where RuleCorrector.endsSentence(words[index]) {
            let cut = words[index + 1].startIndex
            self.init(finished: String(text[..<cut]), running: String(text[cut...]))
            return
        }
        self.init(finished: "", running: text)
    }
}
