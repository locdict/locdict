import AVFoundation
import LocDictCore

/// A piece of audio exactly as the hardware delivered it: one or more streams, each with
/// interleaved channels, all of the same length in time.
struct CapturedAudio: Sendable, Equatable {
    struct Stream: Sendable, Equatable {
        var channels: Int
        /// Interleaved samples: first sample of every channel, then the second of every channel, …
        var samples: [Float]
    }

    /// Has to stay the same during a recording. The number of channels need not: every piece is
    /// averaged by itself.
    var sampleRate: Double
    var streams: [Stream]

    init(sampleRate: Double, streams: [Stream]) {
        self.sampleRate = sampleRate
        // The system delivers a stream that is switched off without samples.
        self.streams = streams.filter { $0.channels > 0 && !$0.samples.isEmpty }
    }

    /// Samples per channel.
    var frameCount: Int {
        streams.map { $0.samples.count / $0.channels }.min() ?? 0
    }

    /// The average of all channels.
    func mono() -> [Float] {
        if streams.count == 1, streams[0].channels == 1 { return streams[0].samples }
        let frames = frameCount
        var mixed = [Float](repeating: 0, count: frames)
        for stream in streams {
            for frame in 0..<frames {
                for channel in 0..<stream.channels {
                    mixed[frame] += stream.samples[frame * stream.channels + channel]
                }
            }
        }
        let scale = 1 / Float(max(1, streams.reduce(0) { $0 + $1.channels }))
        for frame in 0..<frames { mixed[frame] *= scale }
        return mixed
    }
}

/// Converts consecutive pieces of audio to the format of the speech engines: 16 kHz, mono.
///
/// One converter belongs to one recording. It keeps a few samples back between two pieces, so
/// that the seams are inaudible; `finish` returns them.
final class SampleConverter {
    /// `nil` when the input already has the right sample rate.
    private let resampler: AVAudioConverter?
    private let input: AVAudioFormat
    private let output: AVAudioFormat

    /// Returns `nil` if the system cannot convert from this sample rate.
    init?(sampleRate: Double) {
        guard sampleRate > 0,
            let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
            let output = AVAudioFormat(standardFormatWithSampleRate: AudioClip.sampleRate, channels: 1)
        else { return nil }
        self.input = input
        self.output = output
        if sampleRate == AudioClip.sampleRate {
            resampler = nil
        } else {
            guard let resampler = AVAudioConverter(from: input, to: output) else { return nil }
            self.resampler = resampler
        }
    }

    func convert(_ audio: CapturedAudio) -> [Float] {
        let samples = audio.mono()
        guard let resampler else { return samples }
        guard !samples.isEmpty,
            let piece = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = piece.floatChannelData?[0]
        else { return [] }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        piece.frameLength = AVAudioFrameCount(samples.count)
        return run(resampler, piece: piece, whenEmpty: .noDataNow)
    }

    /// Returns the samples still held back. The converter must not be used afterwards.
    func finish() -> [Float] {
        guard let resampler else { return [] }
        return run(resampler, piece: nil, whenEmpty: .endOfStream)
    }

    private func run(_ resampler: AVAudioConverter, piece: AVAudioPCMBuffer?, whenEmpty: AVAudioConverterInputStatus) -> [Float] {
        let expected = Double(piece?.frameLength ?? 0) * output.sampleRate / input.sampleRate
        let capacity = AVAudioFrameCount(expected) + 512
        // The converter calls the block before `convert` returns, on the same thread.
        nonisolated(unsafe) var pending = piece
        var result: [Float] = []
        while let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) {
            var error: NSError?
            let status = resampler.convert(to: buffer, error: &error) { _, inputStatus in
                guard let next = pending else {
                    inputStatus.pointee = whenEmpty
                    return nil
                }
                pending = nil
                inputStatus.pointee = .haveData
                return next
            }
            if status != .error, let channel = buffer.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            }
            // `haveData` means the buffer was filled completely and there may be more.
            guard status == .haveData, buffer.frameLength > 0 else { break }
        }
        return result
    }
}
