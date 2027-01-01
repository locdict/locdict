import Foundation
import LocDictCore
import Testing

@testable import LocDictAudio

@Suite struct SampleConverterTests {
    /// A tone, delivered the way hardware does: in pieces of 512 frames.
    private func pieces(rate: Double, seconds: Double, amplitudes: [Float], frequency: Double = 440) -> [CapturedAudio] {
        let frames = Int(rate * seconds)
        return stride(from: 0, to: frames, by: 512).map { start in
            var samples: [Float] = []
            for frame in start..<min(start + 512, frames) {
                let value = Float(sin(2 * .pi * frequency * Double(frame) / rate))
                samples += amplitudes.map { $0 * value }
            }
            return CapturedAudio(sampleRate: rate, streams: [.init(channels: amplitudes.count, samples: samples)])
        }
    }

    private func convertAll(_ pieces: [CapturedAudio], rate: Double) throws -> [Float] {
        let converter = try #require(SampleConverter(sampleRate: rate))
        return pieces.flatMap(converter.convert) + converter.finish()
    }

    /// Loudness without the first and last tenth of a second.
    private func level(_ samples: [Float]) -> Float {
        let middle = samples.dropFirst(1600).dropLast(1600)
        return (middle.reduce(0) { $0 + $1 * $1 } / Float(middle.count)).squareRoot()
    }

    @Test(arguments: [48_000.0, 44_100, 24_000, 96_000, 16_000, 8_000])
    func everySampleRateKeepsLengthAndLevel(rate: Double) throws {
        let result = try convertAll(pieces(rate: rate, seconds: 2, amplitudes: [0.5]), rate: rate)
        #expect(abs(result.count - 32_000) <= 32)
        #expect(abs(level(result) - 0.5 / Float(2).squareRoot()) < 0.01)
    }

    @Test func stereoIsAveraged() throws {
        let result = try convertAll(pieces(rate: 48_000, seconds: 1, amplitudes: [0.6, 0.2]), rate: 48_000)
        #expect(abs(result.count - 16_000) <= 32)
        #expect(abs(level(result) - 0.4 / Float(2).squareRoot()) < 0.01)
    }

    @Test func seamsBetweenPiecesAreInaudible() throws {
        let result = try convertAll(pieces(rate: 44_100, seconds: 1, amplitudes: [0.5]), rate: 44_100)
        // A 440 Hz tone at this level never changes by more than this between two samples.
        let steepest = Float(0.5 * 2 * .pi * 440 / 16_000) * 1.02
        let middle = result.dropFirst(200).dropLast(200)
        #expect(zip(middle, middle.dropFirst()).allSatisfy { abs($0 - $1) <= steepest })
    }

    @Test func soundStaysAtItsPointInTime() throws {
        var samples = [Float](repeating: 0, count: 48_000)
        samples[24_000] = 1
        let audio = CapturedAudio(sampleRate: 48_000, streams: [.init(channels: 1, samples: samples)])
        let result = try convertAll([audio], rate: 48_000)
        let peak = try #require(result.indices.max { abs(result[$0]) < abs(result[$1]) })
        #expect(abs(peak - 8_000) <= 16)
    }

    @Test func samplesAtTheRightRatePassUnchanged() throws {
        let audio = CapturedAudio(sampleRate: 16_000, streams: [.init(channels: 1, samples: [0.1, -0.2, 0.3])])
        #expect(try convertAll([audio], rate: 16_000) == [0.1, -0.2, 0.3])
    }

    @Test func channelsOfSeveralStreamsAreAveraged() {
        let audio = CapturedAudio(
            sampleRate: 48_000,
            streams: [
                .init(channels: 2, samples: [0.3, 0.6, 0, 0]),
                .init(channels: 1, samples: [0.9, 0.3]),
                .init(channels: 0, samples: []),
            ])
        #expect(audio.frameCount == 2)
        #expect(zip(audio.mono(), [0.6, 0.1] as [Float]).allSatisfy { abs($0 - $1) < 0.0001 })
    }

    /// The system delivers a stream that is switched off without samples.
    @Test func aStreamWithoutSamplesDoesNotSilenceTheOthers() {
        let audio = CapturedAudio(
            sampleRate: 48_000, streams: [.init(channels: 2, samples: []), .init(channels: 1, samples: [0.9, 0.3])])
        #expect(audio.mono() == [0.9, 0.3])
    }

    @Test(arguments: [48_000.0, 44_100])
    func manySmallPiecesAndVeryShortRecordingsKeepTheirLength(rate: Double) throws {
        func convert(pieces: Int, of frames: Int) throws -> Int {
            let piece = CapturedAudio(sampleRate: rate, streams: [.init(channels: 1, samples: [Float](repeating: 0.1, count: frames))])
            return try convertAll([CapturedAudio](repeating: piece, count: pieces), rate: rate).count
        }
        #expect(abs(try convert(pieces: 20_000, of: 32) - Int(640_000 * 16_000 / rate)) <= 32)
        #expect(abs(try convert(pieces: 1, of: 480) - Int(480 * 16_000 / rate)) <= 32)
    }

    @Test func emptyAudioGivesNothing() throws {
        #expect(try convertAll([CapturedAudio(sampleRate: 48_000, streams: [])], rate: 48_000).isEmpty)
        #expect(SampleConverter(sampleRate: 0) == nil)
    }
}
