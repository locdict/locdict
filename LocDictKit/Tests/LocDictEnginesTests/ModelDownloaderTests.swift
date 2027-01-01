import Foundation
import Synchronization
import Testing
@testable import LocDictEngines

/// Serves made-up contents instead of using the network, in small portions.
private final class FakeFetcher: FileFetcher {
    private let contents: [String: Data]
    /// Stops halfway through this file until the task is cancelled.
    private let stallsAt: String?
    private let fetchedPaths = Mutex<[String]>([])
    private let stalled = AsyncStream.makeStream(of: Void.self)

    init(_ contents: [String: Data], stallsAt: String? = nil) {
        self.contents = contents
        self.stallsAt = stallsAt
    }

    var fetched: [String] { fetchedPaths.withLock { $0 } }

    func untilStalled() async {
        for await _ in stalled.stream { return }
    }

    func fetch(_ url: URL, to destination: URL, received: @escaping @Sendable (Int64) throws -> Void) async throws {
        guard let (path, data) = contents.first(where: { url.path.hasSuffix("/q8/" + $0.key) }) else {
            throw ModelDownloadError.httpStatus(404)
        }
        fetchedPaths.withLock { $0.append(path) }
        var written = Data()
        while written.count < data.count {
            try Task.checkCancellation()
            let portion = data.dropFirst(written.count).prefix(max(1, data.count / 4))
            try received(Int64(written.count + portion.count))
            written.append(portion)
            try written.write(to: destination)
            if path == stallsAt, written.count * 2 >= data.count {
                stalled.continuation.yield()
                try await Task.sleep(for: .seconds(60))
            }
        }
    }
}

private final class ProgressLog: Sendable {
    private let entries = Mutex<[ModelDownloadProgress]>([])
    var values: [ModelDownloadProgress] { entries.withLock { $0 } }
    func add(_ progress: ModelDownloadProgress) { entries.withLock { $0.append(progress) } }
}

private let program = "Encoder.mlmodelc/model.mil"
private let weights = "Encoder.mlmodelc/weights/weight.bin"
private let vocabulary = "vocab.json"

@Suite(.timeLimit(.minutes(1))) struct ModelDownloaderTests {
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aCompleteDownloadIsInstalled() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let fetcher = FakeFetcher(f.contents)
        try await ModelDownloader(store: f.store, fetcher: fetcher).download(f.manifest)
        #expect(f.store.state(of: f.manifest) == .installed)
        #expect(throws: Never.self) { try f.store.verify(f.store.folder(for: f.manifest), against: f.manifest) }
        #expect(fetcher.fetched == [program, weights, vocabulary])
        #expect(!exists(f.store.stagingFolder(for: f.manifest)))
    }

    @Test func progressNeverGoesBackAndEndsComplete() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let log = ProgressLog()
        try await ModelDownloader(store: f.store, fetcher: FakeFetcher(f.contents)).download(f.manifest) { log.add($0) }
        let received = log.values.map(\.receivedBytes)
        #expect(received.first == 0)
        #expect(received.last == f.manifest.totalBytes)
        #expect(received.count > f.manifest.files.count + 1)
        #expect(zip(received, received.dropFirst()).allSatisfy { $0 < $1 })
        #expect(log.values.allSatisfy { $0.totalBytes == f.manifest.totalBytes })
    }

    @Test func wrongContentsAreNotInstalledAndFetchedAgain() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        var wrong = f.contents
        wrong[weights] = Data(repeating: 8, count: 5_000)
        await #expect(throws: ModelStoreError.checksumMismatch(file: weights)) {
            try await ModelDownloader(store: f.store, fetcher: FakeFetcher(wrong)).download(f.manifest)
        }
        #expect(f.store.state(of: f.manifest) == .notInstalled)

        let second = FakeFetcher(f.contents)
        try await ModelDownloader(store: f.store, fetcher: second).download(f.manifest)
        #expect(second.fetched == [weights])
        #expect(f.store.state(of: f.manifest) == .installed)
    }

    @Test func aCancelledDownloadContinuesWithTheMissingFiles() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let first = FakeFetcher(f.contents, stallsAt: weights)
        let task = Task { try await ModelDownloader(store: f.store, fetcher: first).download(f.manifest) }
        await first.untilStalled()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(f.store.state(of: f.manifest) == .notInstalled)
        let staging = f.store.stagingFolder(for: f.manifest)
        #expect(exists(staging.appending(path: program)))
        #expect(!exists(staging.appending(path: weights)))

        let second = FakeFetcher(f.contents)
        let log = ProgressLog()
        try await ModelDownloader(store: f.store, fetcher: second).download(f.manifest) { log.add($0) }
        #expect(second.fetched == [weights, vocabulary])
        #expect(log.values.first?.receivedBytes == Int64(f.contents[program]?.count ?? 0))
        #expect(log.values.last?.receivedBytes == f.manifest.totalBytes)
        #expect(f.store.state(of: f.manifest) == .installed)
    }

    @Test func withoutEnoughSpaceNothingIsFetched() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        var manifest = f.manifest
        manifest.files[0].bytes = 1 << 60
        let fetcher = FakeFetcher(f.contents)
        let error = await #expect(throws: ModelStoreError.self) {
            try await ModelDownloader(store: f.store, fetcher: fetcher).download(manifest)
        }
        guard case .notEnoughSpace(let needed, _) = error else {
            Issue.record("unexpected error")
            return
        }
        #expect(needed == manifest.totalBytes + manifest.totalBytes / 10)
        #expect(fetcher.fetched.isEmpty)
        #expect(!exists(f.store.stagingFolder(for: manifest)))
    }

    @Test func aServerThatSendsTooMuchIsStopped() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        var tooLong = f.contents
        tooLong[weights] = Data(repeating: 7, count: 50_000)
        let fetcher = FakeFetcher(tooLong)
        let log = ProgressLog()
        await #expect(throws: ModelDownloadError.tooManyBytes(file: weights)) {
            try await ModelDownloader(store: f.store, fetcher: fetcher).download(f.manifest) { log.add($0) }
        }
        #expect(fetcher.fetched == [program, weights])
        #expect(!exists(f.store.stagingFolder(for: f.manifest).appending(path: weights)))
        #expect(log.values.allSatisfy { $0.receivedBytes <= $0.totalBytes })
        #expect(f.store.state(of: f.manifest) == .notInstalled)
    }

    @Test func aFileThatIsTooShortEndsTheDownload() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        var short = f.contents
        short[weights] = Data(repeating: 7, count: 100)
        let fetcher = FakeFetcher(short)
        await #expect(throws: ModelStoreError.incomplete(file: weights)) {
            try await ModelDownloader(store: f.store, fetcher: fetcher).download(f.manifest)
        }
        #expect(fetcher.fetched == [program, weights])
    }

    @Test func aFailedDownloadLeavesTheInstalledModelAlone() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest))
        var wrong = f.contents
        wrong[vocabulary] = Data("broken!".utf8)
        await #expect(throws: ModelStoreError.checksumMismatch(file: vocabulary)) {
            try await ModelDownloader(store: f.store, fetcher: FakeFetcher(wrong)).download(f.manifest)
        }
        #expect(f.store.state(of: f.manifest) == .installed)
        #expect(throws: Never.self) { try f.store.verify(f.store.folder(for: f.manifest), against: f.manifest) }
    }

    @Test func theSameModelIsNotDownloadedTwiceAtOnce() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let fetcher = FakeFetcher(f.contents, stallsAt: vocabulary)
        let downloader = ModelDownloader(store: f.store, fetcher: fetcher)
        let task = Task { try await downloader.download(f.manifest) }
        await fetcher.untilStalled()
        await #expect(throws: ModelDownloadError.alreadyRunning) { try await downloader.download(f.manifest) }
        #expect(fetcher.fetched == [program, weights, vocabulary])
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aFolderThatCannotBeWrittenIsReportedWithoutItsPath() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        // A file where the staging folder should be.
        try Data().write(to: f.root.appending(path: ".staging-" + f.manifest.id))
        await #expect(throws: ModelDownloadError.cannotWrite) {
            try await ModelDownloader(store: f.store, fetcher: FakeFetcher(f.contents)).download(f.manifest)
        }
    }
}

@Suite struct DownloadAddressRuleTests {
    @Test func onlyTheFixedHostIsAStart() throws {
        #expect(DownloadAddressRule.allowsStart(try #require(URL(string: "https://huggingface.co/a/b"))))
        #expect(DownloadAddressRule.allowsStart(try #require(URL(string: "https://HuggingFace.co:443/a"))))
        #expect(!DownloadAddressRule.allowsStart(try #require(URL(string: "https://cdn-lfs.hf.co/a"))))
    }

    @Test(arguments: [
        "https://cdn-lfs.huggingface.co/x", "https://cas-bridge.xethub.hf.co/x?sig=1", "https://CDN.HF.CO/x",
        "https://huggingface.co/api/x",
    ])
    func redirectsWithinTheDownloadHostsAreFollowed(address: String) throws {
        #expect(DownloadAddressRule.allowsRedirect(to: try #require(URL(string: address))))
    }

    @Test(arguments: [
        "http://huggingface.co/x", "http://cdn.hf.co/x", "ftp://huggingface.co/x", "file:///etc/hosts",
        "https://huggingface.co.evil.example/x", "https://evilhf.co/x", "https://evilhuggingface.co/x",
        "https://cdn.hf.co.evil.example/x", "https://evil.example/huggingface.co",
        "https://evil.example/?u=.hf.co", "https://evil.example#.hf.co", "https://huggingface.co@evil.example/x",
        "https://user:secret@huggingface.co/x", "https://huggingface.co:8443/x", "https://127.0.0.1/x", "https:///x",
    ])
    func everythingElseIsRefused(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(!DownloadAddressRule.allowsStart(url))
        #expect(!DownloadAddressRule.allowsRedirect(to: url))
    }
}

/// Answers every request inside the process, so nothing reaches the network. The path says how.
private final class StubServer: URLProtocol {
    static let body = Data(repeating: 5, count: 3_000)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let client else { return }
        func answer(_ status: Int) {
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:]) else { return }
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Self.body)
            client.urlProtocolDidFinishLoading(self)
        }
        func redirect(to address: String) {
            guard let target = URL(string: address),
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": address])
            else { return }
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        switch url.path {
        case "/file": answer(200)
        case "/missing": answer(404)
        case "/partial": answer(206)
        case "/moved": redirect(to: "https://cdn.hf.co/file")
        case "/lured-away": redirect(to: "https://evil.example/file")
        case "/unprotected": redirect(to: "http://cdn.hf.co/file")
        case "/offline": client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case "/slow": client.urlProtocol(self, didFailWithError: URLError(.timedOut))
        default: break  // never answers
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct URLSessionFileFetcherTests {
    private let fetcher = URLSessionFileFetcher {
        let configuration = URLSessionFileFetcher.privateConfiguration()
        configuration.protocolClasses = [StubServer.self]
        return configuration
    }

    private func withDestination(_ body: (URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "fetch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    private func address(_ path: String) throws -> URL { try #require(URL(string: "https://huggingface.co" + path)) }

    @Test(arguments: ["/file", "/moved"])
    func aFileIsWrittenAndItsBytesAreReported(path: String) async throws {
        try await withDestination { destination in
            try Data(repeating: 1, count: 9_000).write(to: destination)
            let last = Mutex<Int64>(0)
            try await fetcher.fetch(address(path), to: destination) { bytes in last.withLock { $0 = bytes } }
            let written = try Data(contentsOf: destination)
            #expect(written == StubServer.body)
            #expect(last.withLock { $0 } == Int64(StubServer.body.count))
        }
    }

    @Test(arguments: [
        ("/missing", ModelDownloadError.httpStatus(404)), ("/partial", .httpStatus(206)),
        ("/lured-away", .addressNotAllowed), ("/unprotected", .addressNotAllowed),
        ("/slow", .timedOut), ("/offline", .connectionFailed(code: URLError.Code.notConnectedToInternet.rawValue)),
    ])
    func aFailureIsReportedAndNothingIsWritten(path: String, error: ModelDownloadError) async throws {
        try await withDestination { destination in
            await #expect(throws: error) { try await fetcher.fetch(address(path), to: destination) { _ in } }
            let written = try Data(contentsOf: destination)
            #expect(written.isEmpty)
        }
    }

    @Test func anAddressThatIsNotPermittedIsNotEvenTried() async throws {
        try await withDestination { destination in
            let url = try #require(URL(string: "https://evil.example/file"))
            await #expect(throws: ModelDownloadError.addressNotAllowed) {
                try await fetcher.fetch(url, to: destination) { _ in }
            }
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
    }

    @Test func theReceiverCanStopTheTransfer() async throws {
        try await withDestination { destination in
            await #expect(throws: ModelDownloadError.tooManyBytes(file: "x")) {
                try await fetcher.fetch(address("/file"), to: destination) { _ in throw ModelDownloadError.tooManyBytes(file: "x") }
            }
            let written = try Data(contentsOf: destination)
            #expect(written.isEmpty)
        }
    }

    @Test(arguments: [0, 1, 50])
    func cancellingEndsATransferWithoutAnAnswer(milliseconds: Int) async throws {
        try await withDestination { destination in
            let url = try address("/silent")
            let task = Task { [fetcher] in try await fetcher.fetch(url, to: destination) { _ in } }
            try await Task.sleep(for: .milliseconds(milliseconds))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
    }

    @Test func nothingIsStoredAndNothingPersonalIsSent() {
        let configuration = URLSessionFileFetcher.privateConfiguration()
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(configuration.timeoutIntervalForRequest == 60)
        #expect(configuration.httpAdditionalHeaders as? [String: String] == ["User-Agent": "LocDict", "Accept-Language": "en"])
    }
}
