import AVFoundation
import CoreAudio
import LocDictCore
import Synchronization

/// Records from the microphone for one dictation at a time.
///
/// The microphone is open only between `start` and `stop` or `abort`, never ahead of time. Audio
/// stays in memory. Permission is only looked up here, never requested.
///
/// Every contact with the audio system happens on a queue of its own per recording, because any
/// of these calls may block forever when the system's audio service hangs. This actor only waits
/// for the answer, with a time limit. A microphone that opens after the limit is closed again.
public actor MicrophoneCapture: AudioCapture {
    public struct Limits: Sendable, Equatable {
        /// `start` gives up after this many seconds without audio.
        public var start: TimeInterval
        /// Longest recording in seconds. Also strikes when no more audio arrives. Not a limit
        /// for dictations, which may be long: an emergency brake for a recording that was started
        /// by accident and never ended, so that it does not fill the memory for days.
        public var length: TimeInterval
        /// Seconds to wait for the microphone to close. After that it closes in the background.
        public var close: TimeInterval

        public init(start: TimeInterval = 4, length: TimeInterval = 3600, close: TimeInterval = 0.5) {
            self.start = start
            self.length = length
            self.close = close
        }
    }

    private let hardware: any MicrophoneHardware
    private let limits: Limits
    private let microphone: @Sendable () async -> MicrophoneChoice
    private let sleep: Sleeper
    private var current: (recording: Recording, buffer: ClipBuffer)?

    /// - Parameter microphone: The user's choice, asked for at the start of every recording. It
    ///   must only look up the setting and never ask the audio system: which device the choice
    ///   means is found out here, where a hanging audio system does no harm.
    public init(limits: Limits = Limits(), microphone: @escaping @Sendable () async -> MicrophoneChoice = { .preferBuiltIn }) {
        self.init(hardware: SystemMicrophoneHardware(), limits: limits, microphone: microphone, sleep: realSleep)
    }

    init(
        hardware: any MicrophoneHardware,
        limits: Limits = Limits(),
        microphone: @escaping @Sendable () async -> MicrophoneChoice = { .preferBuiltIn },
        sleep: @escaping Sleeper
    ) {
        self.hardware = hardware
        self.limits = limits
        self.microphone = microphone
        self.sleep = sleep
    }

    public func start(onEnd: @escaping @Sendable (CaptureEndReason) -> Void) async throws {
        // The workflow never starts twice. If it did, the first microphone must not stay open.
        await abort()
        let buffer = ClipBuffer()
        let recording = Recording(hardware: hardware, receiver: buffer, length: limits.length, sleep: sleep, onEnd: onEnd)
        do {
            try await recording.open(microphone, limit: limits.start)
        } catch {
            recording.discard()
            await recording.close(limit: limits.close)
            throw error
        }
        current = (recording, buffer)
    }

    public func stop(tail: TimeInterval) async -> AudioClip {
        guard let (recording, buffer) = current else { return AudioClip() }
        current = nil
        if recording.stopRequested(), tail > 0 {
            try? await sleep(tail)
        }
        // Close first: audio that is still on its way belongs to the recording.
        await recording.close(limit: limits.close)
        recording.finish()
        return buffer.takeClip()
    }

    public func abort() async {
        guard let recording = current?.recording else { return }
        current = nil
        recording.discard()
        await recording.close(limit: limits.close)
    }

    /// Never waits for the microphone: it reads what has arrived so far. Once `stop` has begun,
    /// the recording is no longer the current one, and this is empty.
    public func snapshot(from sample: Int) async -> AudioClip {
        current?.buffer.copy(from: sample) ?? AudioClip()
    }
}

// MARK: - Receiver

/// Takes the audio of one recording, piece by piece and in order.
///
/// Called while the recording holds its lock: return quickly and do not call back into it.
protocol AudioReceiver: Sendable {
    func receive(_ chunk: AudioChunk)
}

/// Keeps a recording in memory.
final class ClipBuffer: AudioReceiver {
    private let samples = Mutex<[Float]>([])

    func receive(_ chunk: AudioChunk) {
        samples.withLock { $0.append(contentsOf: chunk.samples) }
    }

    /// What has been received from `sample` on. Nothing is taken away.
    func copy(from sample: Int) -> AudioClip {
        samples.withLock { samples in
            sample < samples.count ? AudioClip(samples: Array(samples[max(sample, 0)...])) : AudioClip()
        }
    }

    /// Returns everything received and forgets it.
    func takeClip() -> AudioClip {
        samples.withLock { samples in
            defer { samples = [] }
            return AudioClip(samples: samples)
        }
    }
}

// MARK: - Hardware boundary

enum MicrophoneEvent: Sendable {
    case audio(CapturedAudio)
    /// The device is gone.
    case lost
}

/// The part of the audio system that a recording needs. Every call may block.
protocol MicrophoneHardware: Sendable {
    /// Whether the user allowed microphone access. Must not ask for it.
    func isPermitted() -> Bool
    func inputDevices() -> InputDevices
    /// Opens the device and starts it. Events arrive one after the other on a thread of the
    /// hardware's own, possibly before this returns.
    func open(_ device: InputDevice, onEvent: @escaping @Sendable (MicrophoneEvent) -> Void) throws -> any OpenMicrophone
}

protocol OpenMicrophone: Sendable {
    /// Closes the device. Everything captured until then has been reported when this returns.
    func close()
}

// MARK: - One recording

/// One recording from opening to closing the microphone.
///
/// Every recording has its own state, queue and receiver, so late audio or a late answer of an
/// earlier recording can never reach a newer one.
private final class Recording: Sendable {
    private struct State {
        enum Phase { case opening, recording, over }
        var phase = Phase.opening
        var sampleRate = 0.0
        var converter: SampleConverter?
        var sampleCount = 0
        var stopRequested = false
        var closing = false
        /// Ends the recording at the length limit, whether or not audio arrives.
        var clock: Task<Void, Never>?
    }

    private let hardware: any MicrophoneHardware
    private let receiver: any AudioReceiver
    private let length: TimeInterval
    private let maximumSamples: Int
    private let sleep: Sleeper
    private let onEnd: @Sendable (CaptureEndReason) -> Void

    private let state = Mutex(State())
    private let started = FirstAnswer<Result<Void, CaptureError>>()
    private let closed = FirstAnswer<Void>()
    /// Opening and closing run here in this order. If opening hangs and comes through late,
    /// the waiting close follows at once.
    private let hardwareQueue = DispatchQueue(label: "microphone", qos: .userInteractive)
    private let microphone = Mutex<(any OpenMicrophone)?>(nil)

    init(
        hardware: any MicrophoneHardware, receiver: any AudioReceiver, length: TimeInterval,
        sleep: @escaping Sleeper, onEnd: @escaping @Sendable (CaptureEndReason) -> Void
    ) {
        self.hardware = hardware
        self.receiver = receiver
        self.length = length
        maximumSamples = AudioClip.sampleCount(for: length)
        self.sleep = sleep
        self.onEnd = onEnd
    }

    /// Opens the microphone and returns when the first audio has arrived.
    func open(_ choice: @escaping @Sendable () async -> MicrophoneChoice, limit: TimeInterval) async throws(CaptureError) {
        // The time limit covers the question for the user's choice, too.
        Task {
            let choice = await choice()
            hardwareQueue.async { [self] in
                do {
                    try openDevice(for: choice)
                } catch {
                    started.give(.failure(error as? CaptureError ?? .failed))
                }
            }
        }
        try await started.value(within: limit, sleep: sleep, otherwise: .failure(.noAnswer)).get()
    }

    private func openDevice(for choice: MicrophoneChoice) throws {
        guard hardware.isPermitted() else { throw CaptureError.notPermitted }
        guard let device = hardware.inputDevices().device(for: choice) else { throw CaptureError.noMicrophone }
        // Given up in the meantime: do not open at all.
        guard state.withLock({ $0.phase != .over }) else { return }
        let opened = try hardware.open(device) { [weak self] event in self?.handle(event) }
        microphone.withLock { $0 = opened }
    }

    /// Announces that the user ended the recording, so `onEnd` is not called any more.
    /// Returns whether audio is still arriving.
    func stopRequested() -> Bool {
        state.withLock { state in
            state.stopRequested = true
            return state.phase == .recording
        }
    }

    /// Closes the microphone. Returns when it is closed, or after `limit` seconds.
    func close(limit: TimeInterval) async {
        beginClosing()
        await closed.value(within: limit, sleep: sleep, otherwise: ())
    }

    private func beginClosing() {
        let first = state.withLock { state in
            state.clock?.cancel()
            state.clock = nil
            defer { state.closing = true }
            return !state.closing
        }
        guard first else { return }
        hardwareQueue.async { [self] in
            let opened = microphone.withLock { microphone in
                defer { microphone = nil }
                return microphone
            }
            opened?.close()
            closed.give(())
        }
    }

    /// Ends the recording and passes on what the converter still holds.
    func finish() {
        state.withLock { state in
            state.phase = .over
            if let rest = state.converter?.finish() { append(rest, to: &state) }
            state.converter = nil
        }
    }

    /// Ends the recording without any further audio.
    func discard() {
        state.withLock { state in
            state.phase = .over
            state.converter = nil
        }
    }

    private func lengthReached() {
        let report: Bool? = state.withLock { state in
            guard state.phase == .recording else { return nil }
            state.phase = .over
            return !state.stopRequested
        }
        guard let report else { return }
        beginClosing()
        if report { onEnd(.limitReached) }
    }

    private func handle(_ event: MicrophoneEvent) {
        enum Consequence { case none, started, failed, ended(CaptureEndReason, report: Bool) }

        let consequence: Consequence = state.withLock { state in
            switch (event, state.phase) {
            case (_, .over):
                return .none

            case (.lost, .opening):
                state.phase = .over
                return .failed

            case (.lost, .recording):
                state.phase = .over
                return .ended(.deviceLost, report: !state.stopRequested)

            case (.audio(let audio), let phase):
                guard audio.frameCount > 0 else { return .none }
                if phase == .opening {
                    guard let converter = SampleConverter(sampleRate: audio.sampleRate) else {
                        state.phase = .over
                        return .failed
                    }
                    state.converter = converter
                    state.sampleRate = audio.sampleRate
                    state.phase = .recording
                    state.clock = Task { [weak self, sleep, length] in
                        do { try await sleep(length) } catch { return }
                        self?.lengthReached()
                    }
                } else if audio.sampleRate != state.sampleRate {
                    state.phase = .over
                    return .ended(.deviceLost, report: !state.stopRequested)
                }
                if let samples = state.converter?.convert(audio) { append(samples, to: &state) }
                if state.sampleCount >= maximumSamples {
                    state.phase = .over
                    return .ended(.limitReached, report: !state.stopRequested)
                }
                return phase == .opening ? .started : .none
            }
        }

        switch consequence {
        case .none: break
        case .started: started.give(.success(()))
        case .failed: started.give(.failure(.failed))
        case .ended(let reason, let report):
            started.give(.success(()))  // Only matters if the very first piece reached the limit.
            beginClosing()
            if report { onEnd(reason) }
        }
    }

    private func append(_ samples: [Float], to state: inout State) {
        let accepted = samples.prefix(maximumSamples - state.sampleCount)
        guard !accepted.isEmpty else { return }
        receiver.receive(AudioChunk(startSample: state.sampleCount, samples: Array(accepted)))
        state.sampleCount += accepted.count
    }
}

/// Holds the first answer given and hands it to whoever waits for it.
final class FirstAnswer<Value: Sendable>: Sendable {
    private struct State {
        var answer: Value?
        var waiting: [CheckedContinuation<Value, Never>] = []
    }

    private let state = Mutex(State())

    func give(_ value: Value) {
        let waiting = state.withLock { state in
            guard state.answer == nil else { return [CheckedContinuation<Value, Never>]() }
            state.answer = value
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume(returning: value) }
    }

    /// The answer; after `seconds` without one, `fallback` becomes the answer.
    func value(within seconds: TimeInterval, sleep: @escaping Sleeper, otherwise fallback: Value) async -> Value {
        // Not a child task: nothing here may wait for work that hangs.
        let timer = Task {
            do { try await sleep(seconds) } catch { return }
            give(fallback)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let answer = state.withLock { state in
                if state.answer == nil { state.waiting.append(continuation) }
                return state.answer
            }
            if let answer { continuation.resume(returning: answer) }
        }
    }
}

// MARK: - The real microphone

/// Reads the microphone directly from the system's audio layer (Core Audio).
///
/// Chosen over `AVAudioEngine` for three reasons: it records from a given device without depending
/// on the system default; every failure is a status code, where the engine raises
/// exceptions that Swift cannot catch; and there is no long-lived object that could remember the
/// format of a device that is gone.
struct SystemMicrophoneHardware: MicrophoneHardware {
    func isPermitted() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func inputDevices() -> InputDevices { .current() }

    func open(_ device: InputDevice, onEvent: @escaping @Sendable (MicrophoneEvent) -> Void) throws -> any OpenMicrophone {
        guard let id = AudioObjectID.device(uid: device.id), id.isAlive, id.inputChannelCount > 0 else {
            throw CaptureError.noMicrophone
        }
        return try SystemMicrophone(device: id, onEvent: onEvent)
    }
}

/// `@unchecked Sendable`: created and closed on the recording's queue, one after the other.
private final class SystemMicrophone: OpenMicrophone, @unchecked Sendable {
    private let device: AudioObjectID
    /// Events leave through this queue, in order. The system's recording thread only copies.
    private let events = DispatchQueue(label: "microphone.events", qos: .userInteractive)
    /// Asks what has changed about the device. Separate, because an answer that does not come
    /// must not hold up the audio.
    private let changes = DispatchQueue(label: "microphone.changes", qos: .userInteractive)
    private var listeners: [PropertyListener] = []
    private var reader: AudioDeviceIOProcID?

    init(device: AudioObjectID, onEvent: @escaping @Sendable (MicrophoneEvent) -> Void) throws {
        self.device = device
        let rate = SampleRate()

        // Listen before reading the values, so no change in between is missed.
        listeners = [
            PropertyListener(device, .global(kAudioDevicePropertyDeviceIsAlive), queue: changes) { [events] in
                // A device that has vanished does not answer at all.
                let alive = device.value(.global(kAudioDevicePropertyDeviceIsAlive), initial: UInt32(0))
                if alive ?? 0 == 0 { events.async { onEvent(.lost) } }
            },
            PropertyListener(device, .global(kAudioDevicePropertyNominalSampleRate), queue: changes) {
                rate.value = device.sampleRate
            },
        ].compactMap(\.self)
        rate.value = device.sampleRate

        // Devices deliver 32-bit float samples unless another program took exclusive control.
        let format = device.value(.input(kAudioDevicePropertyStreamFormat), initial: AudioStreamBasicDescription())
        guard let format, rate.value > 0, format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32
        else {
            close()
            throw CaptureError.failed
        }

        let created = AudioDeviceCreateIOProcIDWithBlock(&reader, device, nil) { [events] _, input, _, _, _ in
            // On the system's recording thread: copy and get out.
            let audio = CapturedAudio(sampleRate: rate.value, streams: Self.copy(input))
            events.async { onEvent(.audio(audio)) }
        }
        guard created == noErr, let reader, AudioDeviceStart(device, reader) == noErr else {
            close()
            throw CaptureError.failed
        }
    }

    func close() {
        // The microphone first: each of these calls may block and keep the next from happening.
        if let reader {
            AudioDeviceStop(device, reader)
            AudioDeviceDestroyIOProcID(device, reader)
        }
        reader = nil
        listeners.forEach { $0.stop() }
        listeners = []
        // Let everything captured so far arrive.
        events.sync {}
    }

    private static func copy(_ input: UnsafePointer<AudioBufferList>) -> [CapturedAudio.Stream] {
        UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).map { buffer in
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = buffer.mData.map { data in
                Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
            }
            return CapturedAudio.Stream(channels: Int(buffer.mNumberChannels), samples: samples ?? [])
        }
    }
}

/// The device's current sample rate, readable from the recording thread without waiting.
private final class SampleRate: Sendable {
    private let bits = Atomic<UInt64>(0)

    var value: Double {
        get { Double(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}
