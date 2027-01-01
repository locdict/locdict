import Foundation

/// Divides long audio into sections at pauses in the speech.
///
/// This is the one way long audio is split: long dictations use it, jobs from the agent interface
/// use it, and long recordings will use it later.
public struct AudioSplitter: Sendable, Equatable {
    /// No section is longer than this.
    public var maximumLength: TimeInterval
    /// A cut is looked for only after this share of `maximumLength`, so sections do not get tiny.
    public var searchStart: Double
    /// A stretch counts as a pause when its loudest sample stays at or below this level …
    public var silenceLevel: Float
    /// … for at least this long.
    public var minimumPause: TimeInterval
    /// The last section is never shorter than this; the cut before it is moved forward instead.
    public var minimumRest: TimeInterval

    /// Length of the windows in which loudness is measured.
    private static let window: TimeInterval = 0.02

    public init(
        maximumLength: TimeInterval = 35,
        searchStart: Double = 0.5,
        silenceLevel: Float = 0.02,
        minimumPause: TimeInterval = 0.3,
        minimumRest: TimeInterval = 1
    ) {
        self.maximumLength = maximumLength
        self.searchStart = searchStart
        self.silenceLevel = silenceLevel
        self.minimumPause = minimumPause
        self.minimumRest = minimumRest
    }

    /// Sample ranges that cover the clip without gaps or overlap, in order.
    public func sections(of clip: AudioClip) -> [Range<Int>] {
        let total = clip.samples.count
        let limit = AudioClip.sampleCount(for: maximumLength)
        guard limit > 0, total > limit else { return total > 0 ? [0..<total] : [] }

        let windowSize = max(1, AudioClip.sampleCount(for: Self.window))
        // The last section must not get shorter than `minimumRest`: it would give no text.
        let rest = min(AudioClip.sampleCount(for: minimumRest), limit / 2)
        var sections: [Range<Int>] = []
        var start = 0
        while total - start > limit {
            let to = min(start + limit, total - rest)
            let from = min(start + Int(Double(limit) * searchStart), to)
            // Always move forward, whatever the settings are.
            let cut = max(cutPoint(in: clip.samples, from: from, to: to, windowSize: windowSize), start + 1)
            sections.append(start..<cut)
            start = cut
        }
        sections.append(start..<total)
        return sections
    }

    /// The middle of the longest pause between `from` and `to`. Without a real pause, the middle of
    /// the quietest stretch of pause length, which is still better than cutting through a word.
    private func cutPoint(in samples: [Float], from: Int, to: Int, windowSize: Int) -> Int {
        var peaks: [Float] = []
        var index = from
        while index + windowSize <= to {
            var peak: Float = 0
            for sample in samples[index..<(index + windowSize)] { peak = max(peak, abs(sample)) }
            peaks.append(peak)
            index += windowSize
        }
        guard !peaks.isEmpty else { return to }
        let pauseWindows = max(1, Int((minimumPause / Self.window).rounded()))

        // Longest run of quiet windows; a later run wins a tie, which makes the section longer.
        var best: Range<Int>?
        var runStart: Int?
        for (position, peak) in peaks.enumerated() {
            if peak <= silenceLevel {
                if runStart == nil { runStart = position }
            } else if let begin = runStart {
                best = longer(best, begin..<position, minimum: pauseWindows)
                runStart = nil
            }
        }
        if let begin = runStart { best = longer(best, begin..<peaks.count, minimum: pauseWindows) }
        if let best { return from + (best.lowerBound + best.count / 2) * windowSize }

        // No pause: take the quietest stretch of pause length.
        guard peaks.count > pauseWindows else { return to }
        var quietest = 0
        var quietestLevel = Float.greatestFiniteMagnitude
        for begin in 0...(peaks.count - pauseWindows) {
            let level = peaks[begin..<(begin + pauseWindows)].max() ?? 0
            if level <= quietestLevel {
                quietestLevel = level
                quietest = begin
            }
        }
        return from + (quietest + pauseWindows / 2) * windowSize
    }

    private func longer(_ current: Range<Int>?, _ candidate: Range<Int>, minimum: Int) -> Range<Int>? {
        guard candidate.count >= minimum else { return current }
        guard let current else { return candidate }
        return candidate.count >= current.count ? candidate : current
    }
}
