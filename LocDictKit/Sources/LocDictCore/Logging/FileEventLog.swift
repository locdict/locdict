import Foundation

/// Writes the log to a file: one line per entry, with the time in front.
///
/// The file stays small. When it would grow beyond `maximumBytes`, it becomes the "previous" file
/// and a new one starts, so at most two files of that size exist. Writing happens on its own
/// queue and never holds up a dictation; an entry that cannot be written is dropped.
public final class FileEventLog: EventLog {
    private let file: URL
    private let previous: URL
    private let maximumBytes: Int
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "event-log", qos: .utility)

    public init(file: URL, maximumBytes: Int = 1_000_000, now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.previous = Self.previousFile(of: file)
        self.maximumBytes = maximumBytes
        self.now = now
    }

    /// Where the older half of the log is kept: `log.txt` becomes `log.previous.txt`.
    public static func previousFile(of file: URL) -> URL {
        let name = file.deletingPathExtension().lastPathComponent + ".previous." + file.pathExtension
        return file.deletingLastPathComponent().appending(path: name)
    }

    public func record(_ event: LogEvent) {
        let time = now()
        let line = event.line
        queue.async { [self] in write(time, line) }
    }

    /// Returns when everything recorded so far is written. For tests and before the app quits.
    public func flush() {
        queue.sync {}
    }

    private func write(_ time: Date, _ line: String) {
        let stamp = time.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let data = Data("\(stamp) \(line)\n".utf8)
        let path = file.path(percentEncoded: false)
        let manager = FileManager.default
        do {
            let attributes = try? manager.attributesOfItem(atPath: path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            if size > 0, size + data.count > maximumBytes {
                try? manager.removeItem(at: previous)
                try manager.moveItem(at: file, to: previous)
            }
            if !manager.fileExists(atPath: path) {
                try manager.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                guard manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    return
                }
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Dropped: the log must never get in the way of a dictation.
        }
    }
}
