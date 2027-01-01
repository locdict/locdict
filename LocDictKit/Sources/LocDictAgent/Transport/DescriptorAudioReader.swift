import AudioToolbox
import Darwin
import Foundation
import LocDictCore

/// Why a file handed over by a client cannot be transcribed.
public enum AudioReaderError: Error, Equatable, Sendable {
    /// A directory, pipe, device or socket.
    case notARegularFile
    /// The descriptor was not opened for reading.
    case notReadable
    case emptyFile
    case fileTooLarge(limit: Int64)
    /// The audio goes on beyond the allowed duration (in seconds).
    case tooLong(limit: TimeInterval)
    /// Not audio, or a format the system cannot decode.
    case unsupportedFormat(status: OSStatus)
    /// Decoding failed after the file had been opened successfully.
    case readFailed(status: OSStatus)
}

/// Reads audio piece by piece from an open file, without ever knowing a path.
///
/// Delivers mono samples at `AudioClip.sampleRate`. Not thread-safe; use it from one thread.
public final class DescriptorAudioReader {
    public static let defaultMaximumBytes: Int64 = 2 << 30
    public static let defaultMaximumDuration: TimeInterval = 4 * 60 * 60

    /// Samples delivered so far.
    public private(set) var deliveredSampleCount = 0

    private static let framesPerRead = 32_768

    // All properties have a value before anything can throw, so `deinit` also cleans up after a
    // failed initialization.
    private let source: DescriptorSource
    private let maximumDuration: TimeInterval
    private var audioFile: AudioFileID?
    private var converter: ExtAudioFileRef?
    private var channelCount = 1
    private var interleaved: [Float] = []

    /// Checks the file and opens it. Keeps `descriptor` open for as long as the reader exists.
    ///
    /// The file size is taken once, here. Anything appended to the file later is not read.
    public init(
        descriptor: OwnedDescriptor,
        maximumBytes: Int64 = DescriptorAudioReader.defaultMaximumBytes,
        maximumDuration: TimeInterval = DescriptorAudioReader.defaultMaximumDuration
    ) throws {
        source = DescriptorSource(
            descriptor: descriptor,
            size: try Self.checkedSize(of: descriptor.rawValue, maximumBytes: maximumBytes))
        self.maximumDuration = maximumDuration

        try Self.check(
            AudioFileOpenWithCallbacks(
                Unmanaged.passUnretained(source).toOpaque(), readFromSource, nil, sizeOfSource, nil,
                0, &audioFile))
        guard let audioFile else { throw AudioReaderError.unsupportedFormat(status: 0) }
        try Self.check(ExtAudioFileWrapAudioFileID(audioFile, false, &converter))
        guard let converter else { throw AudioReaderError.unsupportedFormat(status: 0) }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try Self.check(
            ExtAudioFileGetProperty(converter, kExtAudioFileProperty_FileDataFormat, &size, &format))
        guard format.mSampleRate > 0, (1...8).contains(format.mChannelsPerFrame) else {
            throw AudioReaderError.unsupportedFormat(status: kAudioFileUnsupportedDataFormatError)
        }

        // Ask for all channels and mix them ourselves: when asked for mono, the converter keeps
        // the first channel and silently drops the others.
        let bytesPerFrame = format.mChannelsPerFrame * UInt32(MemoryLayout<Float>.size)
        var output = AudioStreamBasicDescription(
            mSampleRate: AudioClip.sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: format.mChannelsPerFrame, mBitsPerChannel: 32, mReserved: 0)
        try Self.check(
            ExtAudioFileSetProperty(converter, kExtAudioFileProperty_ClientDataFormat, size, &output))
        // Refuse at once what is clearly too long. Without a stated length, or with a wrong one,
        // `next` still stops at the limit.
        var statedFrames: Int64 = 0
        var statedSize = UInt32(MemoryLayout<Int64>.size)
        if ExtAudioFileGetProperty(
            converter, kExtAudioFileProperty_FileLengthFrames, &statedSize, &statedFrames) == noErr,
            Double(statedFrames) / format.mSampleRate > maximumDuration {
            throw AudioReaderError.tooLong(limit: maximumDuration)
        }
        channelCount = Int(format.mChannelsPerFrame)
        interleaved = [Float](repeating: 0, count: Self.framesPerRead * channelCount)
    }

    deinit {
        if let converter { ExtAudioFileDispose(converter) }
        if let audioFile { AudioFileClose(audioFile) }
    }

    /// The next piece with at most `maximumSamples` samples, or `nil` at the end. A piece is
    /// shorter than asked for only if the audio ends there.
    ///
    /// Throws `.tooLong` as soon as more audio than allowed has actually been decoded; the
    /// length stated in the file is not trusted.
    public func next(maximumSamples: Int) throws -> AudioClip? {
        precondition(maximumSamples > 0)
        guard let converter else { return nil }
        let limit = AudioClip.sampleCount(for: maximumDuration)
        var samples: [Float] = []

        while samples.count < maximumSamples {
            var frames = UInt32(min(maximumSamples - samples.count, Self.framesPerRead))
            let status = interleaved.withUnsafeMutableBytes { buffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channelCount), mDataByteSize: UInt32(buffer.count),
                        mData: buffer.baseAddress))
                return ExtAudioFileRead(converter, &frames, &list)
            }
            guard status == noErr else { throw AudioReaderError.readFailed(status: status) }
            if frames == 0 { break }
            appendMixed(frames: Int(frames), to: &samples)
            guard deliveredSampleCount + samples.count <= limit else {
                throw AudioReaderError.tooLong(limit: maximumDuration)
            }
        }
        deliveredSampleCount += samples.count
        return samples.isEmpty ? nil : AudioClip(samples: samples)
    }

    private func appendMixed(frames: Int, to samples: inout [Float]) {
        if channelCount == 1 {
            samples.append(contentsOf: interleaved[..<frames])
            return
        }
        let scale = 1 / Float(channelCount)
        for start in stride(from: 0, to: frames * channelCount, by: channelCount) {
            var sum: Float = 0
            for index in start..<start + channelCount { sum += interleaved[index] }
            samples.append(sum * scale)
        }
    }

    private static func checkedSize(of descriptor: Int32, maximumBytes: Int64) throws -> Int64 {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw AudioReaderError.notReadable }
        guard info.st_mode & S_IFMT == S_IFREG else { throw AudioReaderError.notARegularFile }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, flags & O_ACCMODE != O_WRONLY else { throw AudioReaderError.notReadable }
        guard info.st_size > 0 else { throw AudioReaderError.emptyFile }
        guard info.st_size <= maximumBytes else {
            throw AudioReaderError.fileTooLarge(limit: maximumBytes)
        }
        // The flags do not reveal every descriptor without read access (e.g. `O_EXEC`).
        var byte: UInt8 = 0
        guard pread(descriptor, &byte, 1, 0) == 1 else { throw AudioReaderError.notReadable }
        return info.st_size
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw AudioReaderError.unsupportedFormat(status: status) }
    }
}

/// What the read callbacks work on.
private final class DescriptorSource {
    let descriptor: OwnedDescriptor
    let size: Int64

    init(descriptor: OwnedDescriptor, size: Int64) {
        self.descriptor = descriptor
        self.size = size
    }
}

/// Uses `pread`, because the read position is shared with the process that opened the file.
private func readFromSource(
    context: UnsafeMutableRawPointer, position: Int64, count: UInt32,
    buffer: UnsafeMutableRawPointer, actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let source = Unmanaged<DescriptorSource>.fromOpaque(context).takeUnretainedValue()
    actualCount.pointee = 0
    // The system searches some damaged files from end to end in tiny steps, which can take
    // minutes. This is the only place where that can be stopped.
    guard !Task.isCancelled else { return kAudioFileUnspecifiedError }
    // Damaged files can lead to positions outside the file.
    guard position >= 0 else { return kAudioFilePositionError }
    guard position < source.size else { return noErr }
    let wanted = Int(min(Int64(count), source.size - position))
    var done = 0
    while done < wanted {
        let result = pread(
            source.descriptor.rawValue, buffer + done, wanted - done, position + Int64(done))
        if result < 0 {
            if errno == EINTR { continue }
            return kAudioFileUnspecifiedError
        }
        // Shorter than when it was opened. Reporting the end here would pass off the rest as
        // the whole recording.
        if result == 0 { return kAudioFileUnspecifiedError }
        done += result
    }
    actualCount.pointee = UInt32(done)
    return noErr
}

private func sizeOfSource(context: UnsafeMutableRawPointer) -> Int64 {
    Unmanaged<DescriptorSource>.fromOpaque(context).takeUnretainedValue().size
}
