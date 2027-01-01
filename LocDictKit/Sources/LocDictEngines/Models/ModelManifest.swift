import Foundation
import LocDictCore

/// The files of one model at one fixed revision. One such list per model ships with the app;
/// nothing else is ever downloaded, and every file is checked against it.
public struct ModelManifest: Codable, Sendable, Equatable {
    public struct File: Codable, Sendable, Equatable {
        /// Path below the model folder, with forward slashes.
        public var path: String
        public var bytes: Int64
        /// SHA-256 of the contents, lowercase hex.
        public var sha256: String

        public init(path: String, bytes: Int64, sha256: String) {
            self.path = path
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    /// The identifier of the model in the catalog.
    public var id: String
    /// Repository on the download host, for example "owner/name".
    public var repository: String
    /// The commit the files are taken from. Never a branch name.
    public var revision: String
    /// Folder inside the repository that holds the files; empty for the top level.
    public var subfolder: String
    public var files: [File]

    public init(id: String, repository: String, revision: String, subfolder: String, files: [File]) {
        self.id = id
        self.repository = repository
        self.revision = revision
        self.subfolder = subfolder
        self.files = files
    }

    public var engine: EngineID { EngineID(rawValue: id) }

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// The list for a model of the catalog, or `nil` for a model that needs no download.
    public static func bundled(for engine: EngineID) throws -> ModelManifest? {
        guard let url = Bundle.module.url(forResource: engine.rawValue, withExtension: "json") else { return nil }
        let manifest = try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url))
        try manifest.validate()
        return manifest
    }

    /// Where a file is downloaded from.
    public func downloadURL(for file: File, host: String = "huggingface.co") -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        let parts = [repository, "resolve", revision, subfolder, file.path].filter { !$0.isEmpty }
        components.path = "/" + parts.joined(separator: "/")
        // The parts were validated; a URL always results.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// Refuses a list that could reach outside its own folder or that names no fixed revision.
    public func validate() throws {
        let name = try Regex(#"[A-Za-z0-9][A-Za-z0-9._-]*"#)
        func isName(_ text: String) -> Bool { (try? name.wholeMatch(in: text)) != nil && !text.contains("..") }

        guard isName(id) else { throw ModelStoreError.invalidManifest("id") }
        let owner = repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard owner.count == 2, owner.allSatisfy(isName) else { throw ModelStoreError.invalidManifest("repository") }
        guard revision.count == 40, revision.allSatisfy({ $0.isHexDigit }) else {
            throw ModelStoreError.invalidManifest("revision")
        }
        guard subfolder.isEmpty || subfolder.split(separator: "/", omittingEmptySubsequences: false).map(String.init).allSatisfy(isName)
        else { throw ModelStoreError.invalidManifest("subfolder") }
        guard !files.isEmpty else { throw ModelStoreError.invalidManifest("files") }
        var seen: Set<String> = []
        for file in files {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, parts.allSatisfy(isName), seen.insert(file.path).inserted else {
                throw ModelStoreError.invalidManifest("path")
            }
            guard file.bytes >= 0, file.sha256.count == 64, file.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                throw ModelStoreError.invalidManifest("file")
            }
        }
    }
}

public enum ModelStoreError: Error, Equatable, Sendable {
    /// The shipped list itself is not acceptable. The text names the field, never a path.
    case invalidManifest(String)
    /// A file is missing or has the wrong size.
    case incomplete(file: String)
    /// A file has the right size but the wrong contents.
    case checksumMismatch(file: String)
    case notEnoughSpace(needed: Int64, available: Int64)
}
