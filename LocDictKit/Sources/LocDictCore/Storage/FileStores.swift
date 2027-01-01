import Foundation

/// Keeps the settings in a file.
public actor FileSettingsStore: SettingsStore {
    private let file: PrivateFile
    private let flavor: BuildFlavor
    private let systemLanguage: SpeechLanguage?
    private var cached: AppSettings?

    public init(file: URL, flavor: BuildFlavor, systemLanguage: SpeechLanguage?) {
        self.file = PrivateFile(file)
        self.flavor = flavor
        self.systemLanguage = systemLanguage
    }

    public func load() -> AppSettings {
        if let cached { return cached }
        let settings: AppSettings
        if let data = file.read() {
            settings = AppSettings.decoded(from: data, flavor: flavor, systemLanguage: systemLanguage)
        } else {
            settings = AppSettings.defaults(for: flavor, systemLanguage: systemLanguage)
        }
        cached = settings
        return settings
    }

    public func save(_ settings: AppSettings) {
        cached = settings
        // A failed write must not stop a dictation; the settings stay valid until the app quits.
        do {
            try file.write(settings.encoded())
            unsaved = false
        } catch {
            unsaved = true
        }
    }

    /// `true` while the file is behind the settings in use, because writing it failed. Saving
    /// again writes it.
    public var hasUnsavedChanges: Bool { unsaved }

    private var unsaved = false
}

extension FileSettingsStore: DictationSettingsSource {
    public func dictationSettings() -> DictationSettings {
        load().dictationSettings
    }
}

/// The word list file is there, but cannot be read or is in no known text encoding.
public enum VocabularyFileError: Error {
    case unreadable
}

/// Reads the user's word list from its file, again for every dictation.
public struct FileVocabularySource: VocabularySource {
    private let file: PrivateFile

    public init(file: URL) {
        self.file = PrivateFile(file)
    }

    public func vocabulary() async -> Vocabulary {
        guard let data = file.read(), let contents = Vocabulary.text(of: data) else { return Vocabulary() }
        return Vocabulary(parsing: contents.text)
    }

    /// Adds the rules of another list that this one does not have yet, at the end of the file, and
    /// returns how many these were. Nothing that is in the file is changed or removed: where both
    /// lists have a rule for the same spoken form (case ignored), the one in the file stays.
    ///
    /// Throws when the file is there but cannot be read or understood: a list that cannot be
    /// read at the moment is never taken for an empty one and written over.
    @discardableResult
    public func merge(_ other: Vocabulary) async throws -> Int {
        let (target, stored, contents) = try stored()
        var known = Set(Vocabulary(parsing: contents.text).rules.map { $0.spoken.lowercased() })
        var lines = ""
        var added = 0
        for rule in other.rules where !known.contains(rule.spoken.lowercased()) {
            let line = Vocabulary.line(for: rule)
            guard !line.isEmpty else { continue }
            // Each line brings a leading line break for a file that does not end with one. One is enough.
            lines += lines.isEmpty ? line : String(line.dropFirst())
            known.insert(rule.spoken.lowercased())
            added += 1
        }
        guard added > 0 else { return 0 }
        // In the encoding of the file, so that the list stays readable in the user's editor.
        guard let addition = lines.data(using: contents.encoding) else { throw VocabularyFileError.unreadable }
        try target.write(stored + addition)
        return added
    }

    /// The whole list as text, comments included, for editing. Empty when there is no list yet.
    ///
    /// Throws when the file is there but cannot be read, as `merge` does.
    public func text() async throws -> String {
        try stored().contents.text
    }

    /// Replaces the whole list with an edited text. It is stored as UTF-8, which every editor reads.
    ///
    /// Throws, and writes nothing, when the list that is there cannot be read at the moment.
    public func replace(with text: String) async throws {
        try stored().target.write(Data(text.utf8))
    }

    /// What the file holds now, and where to write. Read once: what the list knows and what is
    /// written back come from the same bytes.
    private func stored() throws -> (
        target: PrivateFile, data: Data, contents: (text: String, encoding: String.Encoding)
    ) {
        let target = try writableFile()
        var stored = Data()
        do {
            stored = try Data(contentsOf: target.url)
        } catch CocoaError.fileReadNoSuchFile {
            // A list that is not there yet is an empty one. Every other reason is not.
        } catch {
            throw VocabularyFileError.unreadable
        }
        guard let contents = Vocabulary.text(of: stored) else { throw VocabularyFileError.unreadable }
        return (target, stored, contents)
    }

    /// The file to write. A list that is a link, into a synchronized folder for example, stays a
    /// link: the file behind it is written. A link that leads nowhere at the moment is left alone.
    private func writableFile() throws -> PrivateFile {
        let path = file.url.path(percentEncoded: false)
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil else { return file }
        let behind = file.url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: behind.path(percentEncoded: false)) else {
            throw VocabularyFileError.unreadable
        }
        return PrivateFile(behind)
    }
}
