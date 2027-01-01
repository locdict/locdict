import Foundation
import LocDictCore

// The endurance test at the speed of speech: how fast the recordings arrive, and what the live
// preview showed meanwhile. Text is counted here, never kept.

/// How fast the recordings of an endurance test arrive.
public enum SoakPace: Sendable, Equatable {
    /// Complete at once, and the key is released right away.
    case atOnce
    /// At the speed they were spoken. The key is held until a sentence is over.
    case realtime(preview: Bool)

    var isRealtime: Bool { self != .atOnce }
    var hasPreview: Bool { self == .realtime(preview: true) }

    /// Every second time the key is released this long before the end of the sentence, so that it
    /// also happens in the middle of a pass of the preview.
    static let earlyRelease: TimeInterval = 0.5
    /// Someone who speaks at least this long must have had a preview.
    static let previewDue: TimeInterval = 3
}

/// What the live preview did in one dictation.
public struct SoakPreview: Sendable, Equatable {
    /// How often the model was asked while the key was held.
    public var passes = 0
    public var texts = 0
    /// Texts that came after the preview was taken off the screen.
    public var lateTexts = 0
    public var wasHidden = false
}

/// Counts what the live preview shows.
actor CountingDisplay: LivePreviewDisplay {
    enum Event: Sendable, Equatable { case text, hide }
    typealias Entry = (time: ContinuousClock.Instant, event: Event)

    private(set) var entries: [Entry] = []
    var hides: Int { entries.count { $0.event == .hide } }

    func show(_ text: LivePreviewText?) {
        guard let text else { return entries.append((.now, .hide)) }
        // A text without content shows nothing.
        if !text.whole.isEmpty { entries.append((.now, .text)) }
    }

    /// Which entry belongs to which dictation. The display is not told, so it follows from the
    /// order: every dictation shows its texts and then hides them. The next one may start before
    /// the hiding arrives, but shows nothing before the first pause of the preview is over.
    ///
    /// - Parameter starts: When the key was pressed for each dictation, in order.
    static func byDictation(_ entries: [Entry], starts: [ContinuousClock.Instant]) -> [SoakPreview] {
        var rest = entries[...]
        return starts.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1] + .seconds(LivePreview.pause(after: 0)) : nil
            var result = SoakPreview()
            while let entry = rest.first, end.map({ entry.time < $0 }) ?? true {
                // A second one belongs to the next dictation, however soon it was over.
                if entry.event == .hide, result.wasHidden { break }
                switch entry.event {
                case .hide: result.wasHidden = true
                case .text where result.wasHidden: result.lateTexts += 1
                case .text: result.texts += 1
                }
                rest.removeFirst()
            }
            return result
        }
    }
}
