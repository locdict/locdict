import Foundation

/// A stretch of recognized speech with its position in the audio.
///
/// Engines that report no timing return a single segment that spans the whole clip.
public struct TranscriptSegment: Sendable, Equatable {
    public var text: String
    /// Seconds from the start of the audio.
    public var start: TimeInterval
    public var end: TimeInterval
    /// `true` when this stretch could not be recognized. Its `text` is then `Transcript.gapMarker`.
    public var isGap: Bool

    public init(text: String, start: TimeInterval, end: TimeInterval, isGap: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.isGap = isGap
    }

    public static func gap(start: TimeInterval, end: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(text: Transcript.gapMarker, start: start, end: end, isGap: true)
    }
}

/// The result of recognizing one piece of audio.
public struct Transcript: Sendable, Equatable {
    /// Stands in for a stretch of a long dictation that could not be recognized.
    public static let gapMarker = "***"

    public var segments: [TranscriptSegment]
    /// The language the engine worked in, if it reports one.
    public var language: SpeechLanguage?

    public init(segments: [TranscriptSegment] = [], language: SpeechLanguage? = nil) {
        self.segments = segments
        self.language = language
    }

    /// A transcript without timing information.
    public init(text: String, duration: TimeInterval, language: SpeechLanguage? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.segments = trimmed.isEmpty ? [] : [TranscriptSegment(text: trimmed, start: 0, end: duration)]
        self.language = language
    }

    /// All segments joined by single spaces.
    public var text: String {
        segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public var isEmpty: Bool { text.isEmpty }

    /// `true` when at least one stretch could not be recognized.
    public var hasGaps: Bool { segments.contains(where: \.isGap) }

    /// Appends another transcript whose audio started `offset` seconds after this one.
    public mutating func append(_ other: Transcript, offset: TimeInterval) {
        for segment in other.segments {
            var shifted = segment
            shifted.start += offset
            shifted.end += offset
            segments.append(shifted)
        }
        if language == nil { language = other.language }
    }
}
