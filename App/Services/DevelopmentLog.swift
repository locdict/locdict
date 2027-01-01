// Compiled into development builds only: debug builds, and release builds made with
// SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) DEVLOG'. The released app does not contain
// this code. It lives in the app and not in the package, because the package is not reliably
// built with that condition.
#if DEBUG || DEVLOG
import Foundation
import LocDictCore

extension AppPaths {
    /// The dictated text after every step. Named here, so that the released app does not even
    /// know the file.
    var texts: URL { root.appending(path: "texts.txt") }
}

/// Writes the text of every dictation after every step to a file, one line per step:
///
///     2027-01-01T09:00:00.000Z run=7 recognized: the zebra fink sings
///     2027-01-01T09:00:00.004Z run=7 vocabulary: the Zebrafink sings
///     2027-01-01T09:00:00.005Z run=7 corrected: The Zebrafink sings.
///
/// `run` is the number the same dictation has in `log.txt`; it starts at 1 with every launch.
///
/// The file is readable by the user only and stays small: when it would grow beyond
/// `maximumBytes`, it becomes `texts.previous.txt` and a new one starts. Writing happens on its
/// own queue; a line that cannot be written is dropped and never disturbs a dictation.
final class DevelopmentLog: TextTrace {
    private let file: URL
    private let maximumBytes: Int
    private let queue = DispatchQueue(label: "LocDict.development-log", qos: .utility)

    init(file: URL, maximumBytes: Int = 1_000_000) {
        self.file = file
        self.maximumBytes = maximumBytes
    }

    func step(_ step: TextStep, text: String, run: RunID) async {
        let stamp = Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        // One step is one line: line breaks in the text are shown as a sign.
        let visible = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: "⏎")
        let line = "\(stamp) run=\(run.number) \(step.rawValue): \(visible)\n"
        queue.async { [self] in try? write(Data(line.utf8)) }
    }

    /// Returns when everything received so far is written. Call before the app quits.
    func flush() {
        queue.sync {}
    }

    private func write(_ line: Data) throws {
        let manager = FileManager.default
        let path = file.path(percentEncoded: false)
        let size = (try? manager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        if size > 0, size + line.count > maximumBytes {
            let previous = FileEventLog.previousFile(of: file)
            try? manager.removeItem(at: previous)
            try manager.moveItem(at: file, to: previous)
        }
        if !manager.fileExists(atPath: path) {
            try manager.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            // Private from the first moment, not only after the text is in it.
            guard manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }
}
#endif
