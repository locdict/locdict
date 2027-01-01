import CryptoKit
import Foundation
import LocDictCore
import Testing
@testable import LocDictEngines

/// A model store in a temporary folder with a tiny made-up model.
struct StoreFixture {
    let root: URL
    let store: ModelStore
    let manifest: ModelManifest
    let contents: [String: Data]

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "modelstore-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ModelStore(root: root)
        let contents = [
            "vocab.json": Data("{\"a\":1}".utf8),
            "Encoder.mlmodelc/model.mil": Data("program".utf8),
            "Encoder.mlmodelc/weights/weight.bin": Data(repeating: 7, count: 5_000),
        ]
        self.contents = contents
        manifest = ModelManifest(
            id: "tiny", repository: "owner/tiny-model",
            revision: String(repeating: "a", count: 40), subfolder: "q8",
            files: contents.keys.sorted().map { path in
                ModelManifest.File(path: path, bytes: Int64(contents[path]?.count ?? 0), sha256: Self.hex(contents[path] ?? Data()))
            })
    }

    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func write(to folder: URL, changing changes: [String: Data] = [:], omitting omitted: Set<String> = []) throws {
        for (path, data) in contents where !omitted.contains(path) {
            let url = folder.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (changes[path] ?? data).write(to: url)
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct ModelStoreTests {
    @Test func aModelIsInstalledFromTheStagingFolder() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        #expect(f.store.state(of: f.manifest) == .notInstalled)
        try f.write(to: f.store.stagingFolder(for: f.manifest))
        try f.store.install(f.manifest)
        #expect(f.store.state(of: f.manifest) == .installed)
        #expect(f.store.bytesOnDisk(of: f.manifest) == f.manifest.totalBytes)
        #expect(!FileManager.default.fileExists(atPath: f.store.stagingFolder(for: f.manifest).path))
    }

    @Test func aFileWithWrongContentsIsNotInstalled() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        // Same size, other contents: only the checksum can tell.
        try f.write(to: f.store.stagingFolder(for: f.manifest), changing: ["Encoder.mlmodelc/weights/weight.bin": Data(repeating: 8, count: 5_000)])
        #expect(throws: ModelStoreError.checksumMismatch(file: "Encoder.mlmodelc/weights/weight.bin")) {
            try f.store.install(f.manifest)
        }
        #expect(f.store.state(of: f.manifest) == .notInstalled)
    }

    @Test func anIncompleteDownloadIsNotInstalled() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.stagingFolder(for: f.manifest), omitting: ["Encoder.mlmodelc/model.mil"])
        #expect(throws: ModelStoreError.incomplete(file: "Encoder.mlmodelc/model.mil")) { try f.store.install(f.manifest) }
    }

    @Test func aFailedInstallLeavesTheWorkingModelAlone() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.stagingFolder(for: f.manifest))
        try f.store.install(f.manifest)
        try f.write(to: f.store.stagingFolder(for: f.manifest), changing: ["vocab.json": Data("broken!".utf8)])
        #expect(throws: ModelStoreError.self) { try f.store.install(f.manifest) }
        #expect(f.store.state(of: f.manifest) == .installed)
        #expect(throws: Never.self) { try f.store.verify(f.store.folder(for: f.manifest), against: f.manifest) }
    }

    @Test(arguments: ["Encoder.mlmodelc/weights/weight.bin", "Encoder.mlmodelc/model.mil"])
    func aMissingFileMakesTheModelDamaged(path: String) throws {
        // These are the cases in which the speech library crashes instead of reporting an error.
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest), omitting: [path])
        #expect(f.store.state(of: f.manifest) == .damaged)
    }

    @Test func aShortenedFileMakesTheModelDamaged() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest), changing: ["Encoder.mlmodelc/weights/weight.bin": Data(repeating: 7, count: 100)])
        #expect(f.store.state(of: f.manifest) == .damaged)
    }

    @Test func aFolderInPlaceOfAFileIsNotAccepted() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest), omitting: ["vocab.json"])
        try FileManager.default.createDirectory(at: f.store.folder(for: f.manifest).appending(path: "vocab.json"), withIntermediateDirectories: true)
        #expect(f.store.state(of: f.manifest) == .damaged)
    }

    @Test func removingTakesTheModelAndUnfinishedDownloadsAway() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest))
        try f.write(to: f.store.stagingFolder(for: f.manifest))
        try f.store.remove(f.manifest)
        #expect(f.store.state(of: f.manifest) == .notInstalled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).isEmpty)
        try f.store.remove(f.manifest)
    }

    @Test func freeSpaceIsKnownEvenBeforeTheRootExists() throws {
        let store = ModelStore(root: FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)/Models"))
        #expect((store.availableBytes() ?? 0) > 0)
    }
}

@Suite struct ModelManifestTests {
    @Test(arguments: [EngineID.cohereNano, .cohereLarge, .parakeetUltra])
    func theShippedListsAreValidAndMatchTheCatalog(engine: EngineID) throws {
        let manifest = try #require(try ModelManifest.bundled(for: engine))
        #expect(manifest.engine == engine)
        // What the user is told before a download is what the download really is.
        #expect(ModelCatalog.standard.descriptor(for: engine)?.downloadBytes == manifest.totalBytes)
    }

    @Test func appleNeedsNoList() throws {
        #expect(try ModelManifest.bundled(for: .apple) == nil)
    }

    @Test func aFileIsDownloadedFromTheFixedRevision() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let file = try #require(f.manifest.files.first { $0.path == "Encoder.mlmodelc/weights/weight.bin" })
        #expect(f.manifest.downloadURL(for: file).absoluteString
            == "https://huggingface.co/owner/tiny-model/resolve/\(String(repeating: "a", count: 40))/q8/Encoder.mlmodelc/weights/weight.bin")
        var top = f.manifest
        top.subfolder = ""
        #expect(top.downloadURL(for: file).path == "/owner/tiny-model/resolve/\(String(repeating: "a", count: 40))/Encoder.mlmodelc/weights/weight.bin")
    }

    @Test(arguments: [
        "../outside.bin", "/etc/passwd", "weights/../../x", "a//b", "", ".hidden/x", "a/./b",
    ])
    func aPathThatLeavesTheModelFolderIsRefused(path: String) throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        var manifest = f.manifest
        manifest.files[0].path = path
        #expect(throws: ModelStoreError.invalidManifest("path")) { try manifest.validate() }
    }

    @Test func aBranchNameIsNotARevision() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        var manifest = f.manifest
        manifest.revision = "main"
        #expect(throws: ModelStoreError.invalidManifest("revision")) { try manifest.validate() }
        manifest = f.manifest
        manifest.repository = "owner/../other"
        #expect(throws: ModelStoreError.invalidManifest("repository")) { try manifest.validate() }
    }
}
