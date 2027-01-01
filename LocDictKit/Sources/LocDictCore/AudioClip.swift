import Foundation

/// Speech audio as every engine receives it: mono, 16 kHz, 32-bit float samples in -1...1.
///
/// The audio of a dictation exists only in memory. Nothing in this package writes it to disk.
public struct AudioClip: Sendable, Equatable {
    /// The one sample rate used throughout the app.
    public static let sampleRate: Double = 16_000

    public var samples: [Float]

    public init(samples: [Float] = []) {
        self.samples = samples
    }

    /// Length in seconds.
    public var duration: TimeInterval {
        Double(samples.count) / Self.sampleRate
    }

    public var isEmpty: Bool { samples.isEmpty }

    /// Number of samples that make up `seconds` of audio.
    public static func sampleCount(for seconds: TimeInterval) -> Int {
        max(0, Int((seconds * sampleRate).rounded()))
    }

    /// A clip of digital silence.
    public static func silence(seconds: TimeInterval) -> AudioClip {
        AudioClip(samples: [Float](repeating: 0, count: sampleCount(for: seconds)))
    }

    /// The part of the clip between two points in time, clamped to the clip.
    public func slice(from start: TimeInterval, to end: TimeInterval) -> AudioClip {
        let lower = min(max(0, Self.sampleCount(for: start)), samples.count)
        let upper = min(max(lower, Self.sampleCount(for: end)), samples.count)
        return AudioClip(samples: Array(samples[lower..<upper]))
    }

    /// Returns the clip with silence added before and after it.
    public func padded(leading: TimeInterval = 0, trailing: TimeInterval = 0) -> AudioClip {
        let head = [Float](repeating: 0, count: Self.sampleCount(for: leading))
        let tail = [Float](repeating: 0, count: Self.sampleCount(for: trailing))
        return AudioClip(samples: head + samples + tail)
    }

    /// The largest absolute value of a sample. 0 for an empty clip.
    public var peak: Float {
        samples.withUnsafeBufferPointer { samples in
            var peak: Float = 0
            for sample in samples where abs(sample) > peak { peak = abs(sample) }
            return peak
        }
    }

    /// The loudest sample of the quietest half second: what the room sounds like while nobody
    /// speaks, if there is such a moment. `nil` for a clip shorter than a second.
    public func quietestPeak() -> Float? {
        let length = Self.sampleCount(for: 0.5)
        guard length > 0, samples.count >= 2 * length else { return nil }
        return samples.withUnsafeBufferPointer { samples in
            var quietest = Float.infinity
            var start = 0
            while start + length <= samples.count {
                var peak: Float = 0
                for index in start..<(start + length) where abs(samples[index]) > peak { peak = abs(samples[index]) }
                quietest = min(quietest, peak)
                start += length
            }
            return quietest
        }
    }

    /// Samples up to this level belong to a pause, in a recording whose loudest sample is `loudest`.
    ///
    /// The level follows the recording, because a fixed one takes quiet speech for a pause:
    /// measured on one recording played back at a tenth of its level, a fixed 0.02 lost 26 of 35
    /// words, this one none.
    public static func pauseLevel(loudest: Float) -> Float {
        min(0.02, 0.08 * loudest)
    }

    /// Returns the clip with every pause longer than `seconds` cut down to exactly that length.
    /// The first and the last half of what remains are the pause's own edges, so word ends keep
    /// the room tone around them; no artificial silence is inserted.
    ///
    /// A pause is a stretch without a single sample above the threshold. The threshold follows the
    /// loudest sample: a fixed one takes quiet speech for a pause.
    ///
    /// - Parameter loudest: The loudest sample of the recording this clip is a part of, so at least
    ///   as loud as the loudest one in here. Without it, a part that holds nothing but room noise
    ///   would count as speech from end to end.
    public func shorteningPauses(longerThan seconds: TimeInterval, loudest: Float? = nil) -> AudioClip {
        let kept = Self.sampleCount(for: seconds)
        guard samples.count > kept else { return self }
        let head = kept / 2
        let tail = kept - head

        let threshold = Self.pauseLevel(loudest: loudest ?? peak)
        return samples.withUnsafeBufferPointer { samples in

            var shortened: [Float] = []
            /// Everything before this sample is either copied or dropped.
            var done = 0
            var pauseStart = 0
            // The end of the clip ends a pause just like a loud sample does.
            for index in 0...samples.count where index == samples.count || abs(samples[index]) > threshold {
                if index - pauseStart > kept {
                    shortened.append(contentsOf: samples[done..<(pauseStart + head)])
                    done = index - tail
                }
                pauseStart = index + 1
            }
            guard done > 0 else { return self }
            shortened.append(contentsOf: samples[done...])
            return AudioClip(samples: shortened)
        }
    }
}

/// A consecutive piece of captured audio. Capture delivers these to a receiver while recording,
/// so that long recordings never need to be held as one block by the capture side.
public struct AudioChunk: Sendable, Equatable {
    /// Index of the first sample of this chunk within the whole recording.
    public var startSample: Int
    public var samples: [Float]

    public init(startSample: Int, samples: [Float]) {
        self.startSample = startSample
        self.samples = samples
    }
}
