import Foundation
import LocDictCore

/// Keeps the accesses in a private file. It holds digests of the keys, never a key.
public actor FileAccessStore: AccessStore {
    private let file: PrivateFile
    private var cached: [AccessGrant]?

    public init(file: URL) {
        self.file = PrivateFile(file)
    }

    /// The accesses. A missing or unreadable file means "no accesses": nobody gets in.
    public func grants() -> [AccessGrant] {
        if let cached { return cached }
        let grants = file.read().flatMap { try? JSONDecoder().decode([AccessGrant].self, from: $0) } ?? []
        cached = grants
        return grants
    }

    /// Stores a new access. When it cannot be written, it does not exist and this throws.
    public func add(_ grant: AccessGrant) throws {
        let all = grants() + [grant]
        let wasUnsaved = unsaved
        do {
            try save(all)
        } catch {
            // List and file are as they were before: nothing new is waiting to be written.
            unsaved = wasUnsaved
            throw error
        }
        cached = all
    }

    /// Removes an access; `false` when there was nothing to remove.
    ///
    /// The access is gone at once, even when the file cannot be written. Then this throws, because
    /// the access would be back after the next start of the app. Calling it again writes the file
    /// then, although the access is no longer in the list.
    @discardableResult
    public func remove(_ id: UUID) throws -> Bool {
        guard revoke(id) || unsaved else { return false }
        try save(grants())
        return true
    }

    /// Takes an access away in memory only; `false` when there was nothing to take away. The key
    /// is worthless from this moment on. The file is behind until `saveIfNeeded()` has written it.
    @discardableResult
    public func revoke(_ id: UUID) -> Bool {
        let all = grants()
        let rest = all.filter { $0.id != id }
        guard rest.count != all.count else { return false }
        cached = rest
        unsaved = true
        return true
    }

    /// Writes the list when an earlier write failed. Does nothing otherwise.
    public func saveIfNeeded() throws {
        guard unsaved else { return }
        try save(grants())
    }

    /// `true` while the file is behind the list, because writing it failed.
    public var hasUnsavedChanges: Bool { unsaved }

    private var unsaved = false

    private func save(_ grants: [AccessGrant]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try file.write(encoder.encode(grants))
            unsaved = false
        } catch {
            unsaved = true
            throw error
        }
    }
}
