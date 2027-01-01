import AVFAudio
import Darwin
import Foundation
import LocDictCore
import Testing

import LocDictAgent

@Suite struct DescriptorAudioReaderTests {
    @Test func readsMonoFileUnchanged() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("mono.wav", containing: waveFile(seconds: 2, rate: 16_000, amplitudes: [0.5]))

        let samples = try readSamples(from: DescriptorAudioReader(descriptor: .openForReading(path: path)))

        #expect(samples.count == 32_000)
        #expect(abs(loudness(samples) - 0.5 / 2.0.squareRoot()) < 0.001)
    }

    /// Speech recorded on the right channel only must not disappear.
    @Test func mixesAllChannelsAndResamples() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("right.wav", containing: waveFile(seconds: 2, rate: 44_100, amplitudes: [0, 0.8]))

        let samples = try readSamples(from: DescriptorAudioReader(descriptor: .openForReading(path: path)))

        #expect(abs(samples.count - 32_000) <= 32)
        #expect(abs(loudness(samples) - 0.4 / 2.0.squareRoot()) < 0.005)
    }

    @Test func pieceSizeDoesNotChangeTheResult() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 5, rate: 44_100, amplitudes: [0.3, 0.6]))

        let small = try readSamples(from: DescriptorAudioReader(descriptor: .openForReading(path: path)), pieces: 7_001)
        let large = try readSamples(from: DescriptorAudioReader(descriptor: .openForReading(path: path)), pieces: 1_000_000)

        #expect(small == large)
    }

    @Test func readsCompressedFile() throws {
        let directory = try TemporaryDirectory()
        let url = directory.url.appending(path: "a.m4a")
        try writeCompressedTone(to: url, seconds: 2)

        let path = url.path(percentEncoded: false)
        let samples = try readSamples(from: DescriptorAudioReader(descriptor: .openForReading(path: path)))

        #expect(abs(samples.count - 32_000) < 2_000)
        #expect(abs(loudness(samples) - 0.5 / 2.0.squareRoot()) < 0.02)
    }

    @Test func deliversPiecesOfTheRequestedSizeAndCountsThem() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 1, rate: 16_000, amplitudes: [0.5]))
        let reader = try DescriptorAudioReader(descriptor: .openForReading(path: path))

        var sizes: [Int] = []
        while let piece = try reader.next(maximumSamples: 6_000) { sizes.append(piece.samples.count) }

        #expect(sizes == [6_000, 6_000, 4_000])
        #expect(reader.deliveredSampleCount == 16_000)
        #expect(try reader.next(maximumSamples: 6_000) == nil)
    }

    @Test func leavesTheSharedReadPositionAlone() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 1, rate: 16_000, amplitudes: [0.5]))
        let descriptor = try OwnedDescriptor.openForReading(path: path)
        #expect(lseek(descriptor.rawValue, 1000, SEEK_SET) == 1000)

        #expect(try readSamples(from: DescriptorAudioReader(descriptor: descriptor)).count == 16_000)
        #expect(lseek(descriptor.rawValue, 0, SEEK_CUR) == 1000)
    }

    @Test func readerKeepsTheFileOpenAndClosesItAtTheEnd() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 1, rate: 16_000, amplitudes: [0.5]))
        do {
            let reader = try DescriptorAudioReader(descriptor: .openForReading(path: path))
            #expect(openDescriptorCount(forFileAt: path) == 1)
            #expect(try readSamples(from: reader).count == 16_000)
        }
        #expect(openDescriptorCount(forFileAt: path) == 0)
    }

    @Test func stopsAtTheMaximumDuration() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 3, rate: 16_000, amplitudes: [0.5]))

        let exact = try DescriptorAudioReader(descriptor: .openForReading(path: path), maximumDuration: 3)
        #expect(try readSamples(from: exact, pieces: 16_000).count == 48_000)

        // The stated length already shows it.
        #expect(throws: AudioReaderError.tooLong(limit: 1.5)) {
            try DescriptorAudioReader(descriptor: .openForReading(path: path), maximumDuration: 1.5)
        }
    }

    /// The part that is left must not pass for the whole recording.
    @Test func aFileThatIsShortenedMeanwhileIsAnError() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 20, rate: 16_000, amplitudes: [0.5]))
        let reader = try DescriptorAudioReader(descriptor: .openForReading(path: path))
        #expect(try reader.next(maximumSamples: 16_000)?.samples.count == 16_000)
        #expect(truncate(path, 44 + 10 * 32_000) == 0)
        #expect(throws: AudioReaderError.self) {
            while try reader.next(maximumSamples: 16_000) != nil {}
        }
    }

    /// A header that promises more than there is, for example of an interrupted recording.
    @Test func readsWhatIsThereOfAnIncompleteFile() throws {
        let directory = try TemporaryDirectory()
        let whole = waveFile(seconds: 4, rate: 16_000, amplitudes: [0.5])
        let path = try directory.file("a.wav", containing: whole.prefix(44 + 2 * 32_000))
        let reader = try DescriptorAudioReader(descriptor: .openForReading(path: path), maximumDuration: 3)
        #expect(try readSamples(from: reader).count == 32_000)
    }

    @Test func rejectsEmptyFile() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("empty.wav", containing: Data())
        expectRejection(of: path, as: .emptyFile)
    }

    @Test func rejectsWhatIsNotARegularFile() throws {
        let directory = try TemporaryDirectory()
        #expect(mkfifo(directory.path("pipe"), 0o600) == 0)
        for path in [directory.path(""), directory.path("pipe"), "/dev/zero"] {
            expectRejection(of: path, as: .notARegularFile)
        }
    }

    @Test func rejectsTextFile() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("note.wav", containing: Data(String(repeating: "Not audio. ", count: 500).utf8))
        expectRejection(of: path, as: .unsupportedFormat(status: kAudioFileUnsupportedFileTypeError))
        #expect(openDescriptorCount(forFileAt: path) == 0)
    }

    @Test func rejectsFileThatIsTooLarge() throws {
        let directory = try TemporaryDirectory()
        // A file with a hole: large, but takes no space on disk.
        let path = try directory.file("large.wav", containing: Data([0]))
        let limit = DescriptorAudioReader.defaultMaximumBytes
        #expect(truncate(path, limit + 1) == 0)
        expectRejection(of: path, as: .fileTooLarge(limit: limit))
    }

    @Test(arguments: [O_WRONLY, O_EXEC])
    func rejectsDescriptorNotOpenedForReading(mode: Int32) throws {
        let directory = try TemporaryDirectory()
        let path = try directory.file("a.wav", containing: waveFile(seconds: 1, rate: 16_000, amplitudes: [0.5]))
        #expect(chmod(path, 0o700) == 0)
        let descriptor = open(path, mode)
        try #require(descriptor >= 0)
        #expect(throws: AudioReaderError.notReadable) {
            try DescriptorAudioReader(descriptor: OwnedDescriptor(adopting: descriptor))
        }
    }

    private func expectRejection(
        of path: String, as error: AudioReaderError, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(throws: error, sourceLocation: sourceLocation) {
            try DescriptorAudioReader(descriptor: .openForReading(path: path))
        }
    }
}

private func readSamples(from reader: DescriptorAudioReader, pieces: Int = 10_000) throws -> [Float] {
    var samples: [Float] = []
    while let piece = try reader.next(maximumSamples: pieces) { samples += piece.samples }
    return samples
}

/// Root mean square; a sine with amplitude `a` has `a / √2`.
private func loudness(_ samples: [Float]) -> Double {
    let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return samples.isEmpty ? 0 : (energy / Double(samples.count)).squareRoot()
}

/// A 16-bit WAV file with a 440 Hz tone, one amplitude per channel.
private func waveFile(seconds: Double, rate: Int, amplitudes: [Double]) -> Data {
    let frames = Int(seconds * Double(rate))
    let bytesPerFrame = amplitudes.count * 2
    var data = Data()
    func append(_ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: "RIFF".utf8)
    append(UInt32(36 + frames * bytesPerFrame))
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(amplitudes.count))
    append(UInt32(rate))
    append(UInt32(rate * bytesPerFrame))
    append(UInt16(bytesPerFrame))
    append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(UInt32(frames * bytesPerFrame))
    for frame in 0..<frames {
        let value = sin(2 * .pi * 440 * Double(frame) / Double(rate))
        for amplitude in amplitudes { append(Int16((value * amplitude * 32_767).rounded())) }
    }
    return data
}

private func writeCompressedTone(to url: URL, seconds: Double) throws {
    let rate = 44_100.0
    let file = try AVAudioFile(
        forWriting: url,
        settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1])
    let frames = AVAudioFrameCount(seconds * rate)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
    buffer.frameLength = frames
    let samples = try #require(buffer.floatChannelData)[0]
    for frame in 0..<Int(frames) {
        samples[frame] = Float(0.5 * sin(2 * .pi * 440 * Double(frame) / rate))
    }
    try file.write(from: buffer)
    file.close()
}
