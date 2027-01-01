import CryptoKit
import Foundation
import LocDictCore

/// Whether the files of a model are on disk.
public enum ModelInstallState: Sendable, Equatable {
    case notInstalled
    case installed
    /// The folder exists, but a file is missing or has the wrong size. Loading such a model can
    /// crash the app, so it is treated as not usable until it has been downloaded again.
    case damaged
}

/// The models on disk: one folder per model below a root folder that belongs to the app alone.
///
/// A model gets into its folder in one way only: complete in a neighbouring folder, every file
/// checked against the shipped list, then moved into place. The speech library never downloads
/// or deletes anything itself.
public struct ModelStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func folder(for manifest: ModelManifest) -> URL {
        root.appending(path: manifest.id, directoryHint: .isDirectory)
    }

    /// The neighbouring folder a download is collected in.
    public func stagingFolder(for manifest: ModelManifest) -> URL {
        root.appending(path: ".staging-" + manifest.id, directoryHint: .isDirectory)
    }

    /// Quick check without reading file contents: every file is there and has its size.
    /// Cheap enough to run before every load.
    public func state(of manifest: ModelManifest) -> ModelInstallState {
        let folder = folder(for: manifest)
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return .notInstalled }
        return firstIncompleteFile(in: folder, manifest) == nil ? .installed : .damaged
    }

    /// Full check: sizes and SHA-256 of every file. Takes seconds for a large model.
    public func verify(_ folder: URL, against manifest: ModelManifest) throws {
        if let file = firstIncompleteFile(in: folder, manifest) { throw ModelStoreError.incomplete(file: file) }
        for file in manifest.files {
            try Task.checkCancellation()
            guard try Self.sha256(of: folder.appending(path: file.path)) == file.sha256 else {
                throw ModelStoreError.checksumMismatch(file: file.path)
            }
        }
    }

    /// Checks the staged files completely, then puts them in place of whatever was there.
    public func install(_ manifest: ModelManifest) throws {
        let staged = stagingFolder(for: manifest)
        try verify(staged, against: manifest)
        let destination = folder(for: manifest)
        let files = FileManager.default
        if files.fileExists(atPath: destination.path(percentEncoded: false)) {
            try files.removeItem(at: destination)
        }
        try files.moveItem(at: staged, to: destination)
    }

    /// Removes the model and anything left over from an unfinished download.
    public func remove(_ manifest: ModelManifest) throws {
        let files = FileManager.default
        for folder in [folder(for: manifest), stagingFolder(for: manifest)]
        where files.fileExists(atPath: folder.path(percentEncoded: false)) {
            try files.removeItem(at: folder)
        }
    }

    /// Bytes the model takes on disk right now, counting only files of the list.
    public func bytesOnDisk(of manifest: ModelManifest) -> Int64 {
        let folder = folder(for: manifest)
        return manifest.files.reduce(0) { $0 + (Self.size(of: folder.appending(path: $1.path)) ?? 0) }
    }

    /// Free space on the volume of the root folder that the app may use.
    public func availableBytes() -> Int64? {
        var folder = root
        // The root may not exist yet; ask its closest existing parent.
        while !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)), folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
        }
        return try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private func firstIncompleteFile(in folder: URL, _ manifest: ModelManifest) -> String? {
        manifest.files.first { Self.size(of: folder.appending(path: $0.path)) != $0.bytes }?.path
    }

    private static func size(of url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            values.isRegularFile == true, let size = values.fileSize
        else { return nil }
        return Int64(size)
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
