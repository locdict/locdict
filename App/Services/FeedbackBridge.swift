import Foundation
import LocDictAgent
import LocDictCore

/// Carries the text of a running dictation to the preview. It is kept in the model only, until the
/// workflow takes it off the screen, and never reaches the log.
struct PreviewBridge: LivePreviewDisplay {
    let model: AppModel

    func show(_ text: LivePreviewText?) async {
        await MainActor.run { model.previewText = text }
    }
}

/// Carries what happens in the workflow to the windows and to the log.
struct FeedbackBridge: DictationFeedback, AgentActivityObserver {
    let model: AppModel
    let activity: DictationActivity
    let log: any EventLog
    let sounds: SoundPlayer

    func phaseChanged(_ phase: DictationPhase) async {
        await activity.phaseChanged(phase)
        await MainActor.run {
            model.phase = phase
            sounds.phaseChanged(to: phase)
        }
    }

    func show(_ notice: Notice) async {
        await MainActor.run { model.notice = ShownNotice(notice) }
    }

    func runFinished(_ summary: RunSummary, timing: RunTiming) async {
        // The workflow writes the log entry itself.
        switch summary.ending {
        case .inserted, .onClipboard, .textLost:
            await MainActor.run { model.hasLastDictation = true }
        case .noText, .failed, .microphoneUnavailable, .stoppedBeforeRecording:
            break
        }
    }

    func note(_ event: AgentEvent) async {
        // Counts and fixed words only: no name of a program and no text.
        switch event {
        case .connected:
            log.record(LogEvent("agent.connected"))
        case .refused:
            log.record(LogEvent("agent.refused"))
        case .served:
            log.record(LogEvent("agent.served"))
        case .transcriptionStarted:
            log.record(LogEvent("agent.transcription-started"))
            await MainActor.run { model.transcriptionsForPrograms += 1 }
        case .transcriptionEnded(_, let sections, let gaps, let error):
            log.record(LogEvent(
                "agent.transcription-ended",
                LogField("sections", .count(sections)), LogField("gaps", .count(gaps)),
                LogField("failed", .flag(error != nil))))
            await MainActor.run { model.transcriptionsForPrograms = max(0, model.transcriptionsForPrograms - 1) }
        case .disconnected:
            log.record(LogEvent("agent.disconnected"))
        }
    }
}
