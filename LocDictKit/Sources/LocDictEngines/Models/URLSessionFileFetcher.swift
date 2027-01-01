import Foundation
import Synchronization

/// The addresses a model may come from.
enum DownloadAddressRule {
    private static let startHosts: Set<String> = ["huggingface.co"]
    /// Large files are stored on changing hosts below these domains.
    private static let redirectSuffixes = [".huggingface.co", ".hf.co"]

    static func allowsStart(_ url: URL) -> Bool {
        guard let host = secureHost(of: url) else { return false }
        return startHosts.contains(host)
    }

    /// The start host itself is permitted too: it redirects small files to another path of its own.
    static func allowsRedirect(to url: URL) -> Bool {
        guard let host = secureHost(of: url) else { return false }
        return startHosts.contains(host) || redirectSuffixes.contains { host.hasSuffix($0) }
    }

    /// The host of a plain https address: no user name or password, no unusual port.
    private static func secureHost(of url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            url.port == nil || url.port == 443
        else { return nil }
        return url.host()?.lowercased()
    }
}

/// The only place in the app that uses the internet.
public struct URLSessionFileFetcher: FileFetcher {
    private let configuration: @Sendable () -> URLSessionConfiguration

    public init() {
        self.init(configuration: Self.privateConfiguration)
    }

    /// For tests, which answer the requests themselves.
    init(configuration: @escaping @Sendable () -> URLSessionConfiguration) {
        self.configuration = configuration
    }

    /// Nothing is stored, nothing is sent along that says anything about the user or the device.
    static func privateConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The system would otherwise send its version and the languages of the user.
        configuration.httpAdditionalHeaders = ["User-Agent": "LocDict", "Accept-Language": "en"]
        // Starts again with every portion received, so it limits standstill, not the whole download.
        // The limit for the whole download stays at the system default of seven days.
        configuration.timeoutIntervalForRequest = 60
        configuration.waitsForConnectivity = false
        return configuration
    }

    public func fetch(
        _ url: URL, to destination: URL, received: @escaping @Sendable (Int64) throws -> Void
    ) async throws {
        guard DownloadAddressRule.allowsStart(url) else { throw ModelDownloadError.addressNotAllowed }
        try Task.checkCancellation()

        let path = destination.path(percentEncoded: false)
        guard FileManager.default.createFile(atPath: path, contents: nil),
            let handle = FileHandle(forWritingAtPath: path)
        else { throw ModelDownloadError.cannotWrite }
        defer { try? handle.close() }

        let transfer = Transfer(handle: handle, received: received)
        let session = URLSession(configuration: configuration(), delegate: transfer, delegateQueue: nil)
        // The session keeps its delegate until it is invalidated.
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        try await withTaskCancellationHandler {
            task.resume()
            try await transfer.completion()
        } onCancel: {
            task.cancel()
        }
    }
}

/// Follows one transfer. The session calls the delegate methods one after the other.
private final class Transfer: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var bytes: Int64 = 0
        /// The first reason to stop. It explains more than the "cancelled" that follows from it.
        var failure: (any Error)?
        var result: Result<Void, any Error>?
        var waiting: CheckedContinuation<Void, any Error>?
    }

    private let handle: FileHandle
    private let received: @Sendable (Int64) throws -> Void
    private let state = Mutex(State())

    init(handle: FileHandle, received: @escaping @Sendable (Int64) throws -> Void) {
        self.handle = handle
        self.received = received
    }

    /// Waits for the end of the transfer, which may already have come.
    func completion() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let result = state.withLock { state in
                if state.result == nil { state.waiting = continuation }
                return state.result
            }
            if let result { continuation.resume(with: result) }
        }
    }

    private func stop(_ task: URLSessionTask, because error: any Error) {
        state.withLock { if $0.failure == nil { $0.failure = error } }
        task.cancel()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let url = request.url, DownloadAddressRule.allowsRedirect(to: url) {
            completionHandler(request)
        } else {
            stop(task, because: ModelDownloadError.addressNotAllowed)
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Checking the certificate of the server is left to the system; a login is never answered.
        let isServerCheck = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isServerCheck ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 {
            completionHandler(.allow)
        } else {
            stop(dataTask, because: ModelDownloadError.httpStatus(status))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let bytes: Int64? = state.withLock { state in
            guard state.failure == nil else { return nil }
            state.bytes += Int64(data.count)
            return state.bytes
        }
        guard let bytes else { return }
        do {
            try received(bytes)
        } catch {
            return stop(dataTask, because: error)
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            stop(dataTask, because: ModelDownloadError.cannotWrite)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (waiting, result) = state.withLock { state in
            let result: Result<Void, any Error>
            if let failure = state.failure ?? error.map(Self.translated) {
                result = .failure(failure)
            } else {
                result = .success(())
            }
            state.result = result
            defer { state.waiting = nil }
            return (state.waiting, result)
        }
        waiting?.resume(with: result)
    }

    /// Keeps only the code: the original error carries addresses and descriptions.
    private static func translated(_ error: any Error) -> any Error {
        switch (error as? URLError)?.code {
        case .cancelled?: CancellationError()
        case .timedOut?: ModelDownloadError.timedOut
        case let code: ModelDownloadError.connectionFailed(code: (code ?? .unknown).rawValue)
        }
    }
}
