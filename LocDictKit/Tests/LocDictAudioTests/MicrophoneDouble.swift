import Foundation
import LocDictCore
import Synchronization

@testable import LocDictAudio

/// A microphone made of code. Tests decide when it answers and what it hears.
final class FakeMicrophone: MicrophoneHardware {
    enum Opening: Sendable {
        /// Audio arrives as soon as the device is open.
        case speaks([Float])
        /// Opens, but no audio arrives.
        case silent
        case fails
        /// Does not come back from opening before `answer()` is called.
        case hangs
    }

    private struct State {
        var openings: [Opening]
        var permitted = true
        var devices = InputDevices(all: [InputDevice(id: "built-in", name: "Mac Microphone", isBuiltIn: true)])
        var devicesHang = false
        var hangingQuestions = 0
        var opened: [String] = []
        var openCount = 0
        var closeHangs = false
        var soundWhileClosing: [Float] = []
        var listeners: [@Sendable (MicrophoneEvent) -> Void] = []
    }

    private let state: Mutex<State>
    private let hanging = DispatchSemaphore(value: 0)

    /// The last opening repeats for all further recordings.
    ///
    /// With `devicesHang`, asking for the devices does not come back before `recover()`; with
    /// `closeHangs`, closing does not before `answer()`.
    init(
        _ openings: Opening..., permitted: Bool = true, devices: InputDevices? = nil, devicesHang: Bool = false,
        closeHangs: Bool = false, soundWhileClosing: [Float] = []
    ) {
        var state = State(openings: openings)
        state.permitted = permitted
        state.devicesHang = devicesHang
        state.closeHangs = closeHangs
        state.soundWhileClosing = soundWhileClosing
        if let devices { state.devices = devices }
        self.state = Mutex(state)
    }

    /// Devices opened so far, by identifier.
    var opened: [String] { state.withLock { $0.opened } }
    var isOpen: Bool { state.withLock { $0.openCount > 0 } }

    func answer() { hanging.signal() }

    /// Answers all questions for the devices, those already waiting and those to come.
    func recover() {
        let waiting = state.withLock { state in
            state.devicesHang = false
            return state.hangingQuestions
        }
        for _ in 0..<waiting { answer() }
    }

    /// Lets recording number `recording` hear something, at 16 kHz so nothing is converted.
    func hear(_ samples: [Float], recording: Int = 0, sampleRate: Double = 16_000) {
        hear(streams: [.init(channels: 1, samples: samples)], recording: recording, sampleRate: sampleRate)
    }

    func hear(streams: [CapturedAudio.Stream], recording: Int = 0, sampleRate: Double = 16_000) {
        send(.audio(CapturedAudio(sampleRate: sampleRate, streams: streams)), recording)
    }

    func unplug(recording: Int = 0) { send(.lost, recording) }

    private func send(_ event: MicrophoneEvent, _ recording: Int) {
        let listener = state.withLock { $0.listeners.indices.contains(recording) ? $0.listeners[recording] : nil }
        listener?(event)
    }

    func isPermitted() -> Bool { state.withLock { $0.permitted } }
    func inputDevices() -> InputDevices {
        let (hangs, devices) = state.withLock { state in
            if state.devicesHang { state.hangingQuestions += 1 }
            return (state.devicesHang, state.devices)
        }
        if hangs { hanging.wait() }
        return devices
    }

    func open(_ device: InputDevice, onEvent: @escaping @Sendable (MicrophoneEvent) -> Void) throws -> any OpenMicrophone {
        let (opening, number) = state.withLock { state in
            let opening = state.openings.count > 1 ? state.openings.removeFirst() : state.openings[0]
            state.opened.append(device.id)
            state.listeners.append(onEvent)
            return (opening, state.listeners.count - 1)
        }
        switch opening {
        case .fails: throw CaptureError.failed
        case .hangs: hanging.wait()
        case .silent, .speaks: break
        }
        state.withLock { $0.openCount += 1 }
        if case .speaks(let samples) = opening { hear(samples, recording: number) }
        return Handle(microphone: self, number: number)
    }

    private struct Handle: OpenMicrophone {
        let microphone: FakeMicrophone
        let number: Int

        func close() {
            let (hangs, sound) = microphone.state.withLock { ($0.closeHangs, $0.soundWhileClosing) }
            if hangs { microphone.hanging.wait() }
            if !sound.isEmpty { microphone.hear(sound, recording: number) }
            microphone.state.withLock { $0.openCount -= 1 }
        }
    }
}

/// Collects what `onEnd` reports.
final class EndReports: Sendable {
    private let reasons = Mutex<[CaptureEndReason]>([])

    var all: [CaptureEndReason] { reasons.withLock { $0 } }
    var report: @Sendable (CaptureEndReason) -> Void {
        { reason in self.reasons.withLock { $0.append(reason) } }
    }
}

/// Waits until the condition holds, for five seconds at most.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}
