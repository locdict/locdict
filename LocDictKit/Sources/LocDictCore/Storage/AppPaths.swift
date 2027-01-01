import Foundation

/// Where the app keeps its files. Everything lives in one folder that belongs to this app
/// alone; nothing is shared with any other app.
public struct AppPaths: Sendable, Equatable {
    /// Name of the app's folder below Application Support: the identifier of the running app.
    /// A development build has an identifier of its own and with it a folder of its own, and no
    /// build ever shares a folder with another app.
    public static let folderName = folderName(for: Bundle.main.bundleIdentifier)

    /// The folder of the development build. Tests and tools that are not the app get it too.
    static let developmentFolder = "de.locdict.next"

    /// Whether the running app carries the identity of the development build. That build may be
    /// installed next to a released app, so it must never share a dictation key with it unasked.
    public static let isDevelopmentIdentity = folderName == developmentFolder

    /// The helper tool carries the identifier of its app with ".helper" at the end, and so finds
    /// the folder of its app.
    static func folderName(for identifier: String?) -> String {
        guard let identifier, !identifier.hasPrefix("com.apple.") else { return developmentFolder }
        let helper = ".helper"
        return identifier.hasSuffix(helper) ? String(identifier.dropLast(helper.count)) : identifier
    }

    public let root: URL

    public init(root: URL = URL.applicationSupportDirectory.appending(path: AppPaths.folderName, directoryHint: .isDirectory)) {
        self.root = root
    }

    public var settings: URL { root.appending(path: "settings.json") }
    /// The user's word list: plain text, one entry per line, editable in any editor.
    public var vocabulary: URL { root.appending(path: "vocabulary.txt") }
    public var models: URL { root.appending(path: "Models", directoryHint: .isDirectory) }
    /// The accesses of the interface for agents (digests of the keys, never the keys).
    public var accesses: URL { root.appending(path: "accesses.json") }
    /// The private folder of the interface for agents; exists only while the interface is on.
    public var agent: URL { root.appending(path: "agent", directoryHint: .isDirectory) }
    public var log: URL { root.appending(path: "log.txt") }
    /// Exists only while the app has silenced the loudspeaker; says how to undo it after a crash.
    public var mutedOutput: URL { root.appending(path: "muted-output.json") }
    /// Exists from the moment the user has finished the setup.
    public var setupFinished: URL { root.appending(path: "setup-finished") }
}

/// Reads and writes one small private file as a whole.
///
/// Writes replace the file in one step, so a crash never leaves half a file. The folder is
/// readable by the user only.
public struct PrivateFile: Sendable {
    public let url: URL

    public init(_ url: URL) {
        self.url = url
    }

    /// The contents, or `nil` when there is no file or it cannot be read.
    public func read() -> Data? {
        try? Data(contentsOf: url)
    }

    public func write(_ data: Data) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
    }
}
