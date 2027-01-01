import Foundation

/// Knows whether a dictation is under way, for parts of the app that have to stand back while
/// one is: a transcription for another program, for example.
public actor DictationActivity {
    private var active = false
    private let poll: Duration

    public init(poll: Duration = .milliseconds(50)) {
        self.poll = poll
    }

    public var isActive: Bool { active }

    /// Called with every phase a dictation goes through.
    public func phaseChanged(_ phase: DictationPhase) {
        if case .idle = phase { active = false } else { active = true }
    }

    /// Returns as soon as no dictation is under way, or when the task is cancelled.
    public func waitUntilIdle() async {
        while active, !Task.isCancelled {
            try? await Task.sleep(for: poll)
        }
    }
}
