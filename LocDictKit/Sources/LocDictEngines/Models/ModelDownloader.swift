import Foundation
import LocDictCore
import Synchronization

/// Loads one address into one file. The downloader knows nothing else about the network.
public protocol FileFetcher: Sendable {
    /// Writes the contents of `url` to `destination`, replacing a file that is already there.
    ///
    /// `received` is called one call at a time with the bytes of this file received so far, before
    /// they are written. If it throws, the transfer stops and `fetch` throws the same error.
    /// `fetch` returns or throws only after the last write; when its task is cancelled, it stops
    /// promptly with a `CancellationError`. Errors must not carry paths of the user.
    func fetch(_ url: URL, to destination: URL, received: @escaping @Sendable (Int64) throws -> Void) async throws
}

/// Why a download failed. Problems with the files themselves are reported as `ModelStoreError`.
/// No case carries a path of the user; `file` is a path from the shipped list.
public enum ModelDownloadError: Error, Equatable, Sendable {
    /// This model is being downloaded right now.
    case alreadyRunning
    /// The address, or the target of a redirect, is not one of the permitted hosts.
    case addressNotAllowed
    /// The server answered with something other than 200.
    case httpStatus(Int)
    /// No answer or no progress for too long.
    case timedOut
    /// The connection failed; `code` is the raw value of the `URLError` code.
    case connectionFailed(code: Int)
    /// The server sent more bytes than the list names for this file.
    case tooManyBytes(file: String)
    /// A file or folder could not be written, for example because the disk is full.
    case cannotWrite
}

public struct ModelDownloadProgress: Equatable, Sendable {
    public var receivedBytes: Int64
    public var totalBytes: Int64

    public init(receivedBytes: Int64, totalBytes: Int64) {
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
    }
}

/// Downloads a model into its staging folder and has the store check and install it.
///
/// Use one downloader per store: it refuses a second download of a model that is still running.
public actor ModelDownloader {
    private let store: ModelStore
    private let fetcher: any FileFetcher
    private var running: Set<String> = []

    public init(store: ModelStore, fetcher: any FileFetcher) {
        self.store = store
        self.fetcher = fetcher
    }

    /// Returns once the model is installed.
    ///
    /// After a failure or a cancellation the finished files stay in the staging folder, and the next
    /// attempt fetches only the others. An installed model stays in place until the new one is
    /// complete and checked. `progress` never goes backwards; when it reaches the total, the final
    /// check is still to come and takes seconds for a large model.
    public func download(
        _ manifest: ModelManifest, progress: @escaping @Sendable (ModelDownloadProgress) -> Void = { _ in }
    ) async throws {
        try manifest.validate()
        guard running.insert(manifest.id).inserted else { throw ModelDownloadError.alreadyRunning }
        defer { running.remove(manifest.id) }

        let staging = store.stagingFolder(for: manifest)
        var missing: [ModelManifest.File] = []
        for file in manifest.files {
            try Task.checkCancellation()
            if !Self.isFinished(file, in: staging) { missing.append(file) }
        }

        let total = manifest.totalBytes
        let missingBytes = missing.reduce(0) { $0 + $1.bytes }
        // Finished files from an earlier attempt already occupy their space.
        let needed = missingBytes + total / 10
        if let available = store.availableBytes(), available < needed {
            throw ModelStoreError.notEnoughSpace(needed: needed, available: available)
        }

        let meter = ProgressMeter(total: total, report: progress)
        var finishedBytes = total - missingBytes
        meter.advance(to: finishedBytes)
        for file in missing {
            try Task.checkCancellation()
            try await fetch(file, of: manifest, into: staging, after: finishedBytes, meter)
            finishedBytes += file.bytes
            meter.advance(to: finishedBytes)
        }
        try Self.withoutPaths { try store.install(manifest) }
    }

    private func fetch(
        _ file: ModelManifest.File, of manifest: ModelManifest, into staging: URL,
        after finishedBytes: Int64, _ meter: ProgressMeter
    ) async throws {
        let destination = staging.appending(path: file.path)
        try Self.withoutPaths {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        do {
            try await fetcher.fetch(manifest.downloadURL(for: file), to: destination) { bytes in
                guard bytes <= file.bytes else { throw ModelDownloadError.tooManyBytes(file: file.path) }
                meter.advance(to: finishedBytes + bytes)
            }
            // Noticed here, a short file does not cost the download of all the others first.
            guard Self.size(of: destination) == file.bytes else { throw ModelStoreError.incomplete(file: file.path) }
        } catch {
            // Resuming works file by file, so a partial file is of no use.
            try? FileManager.default.removeItem(at: destination)
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    private static func isFinished(_ file: ModelManifest.File, in folder: URL) -> Bool {
        let url = folder.appending(path: file.path)
        return size(of: url) == file.bytes && (try? ModelStore.sha256(of: url)) == file.sha256
    }

    private static func size(of url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    /// Errors of the file system name full paths; they are replaced by one that does not.
    private static func withoutPaths(_ work: () throws -> Void) throws {
        do {
            try work()
        } catch let error as ModelStoreError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw ModelDownloadError.cannotWrite
        }
    }
}

/// Passes on only values that are higher than everything reported before.
private final class ProgressMeter: Sendable {
    private let total: Int64
    private let report: @Sendable (ModelDownloadProgress) -> Void
    private let highest = Mutex<Int64>(-1)

    init(total: Int64, report: @escaping @Sendable (ModelDownloadProgress) -> Void) {
        self.total = total
        self.report = report
    }

    func advance(to bytes: Int64) {
        let isHigher = highest.withLock { highest in
            guard bytes > highest else { return false }
            highest = bytes
            return true
        }
        if isHigher { report(ModelDownloadProgress(receivedBytes: bytes, totalBytes: total)) }
    }
}
