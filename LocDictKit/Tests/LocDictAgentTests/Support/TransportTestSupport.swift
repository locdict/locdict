import Darwin
import Foundation
import LocDictAgent

/// A private directory with a short path (socket paths are limited to 103 bytes), removed at the
/// end of the test.
final class TemporaryDirectory: Sendable {
    let url: URL

    init() throws {
        let name = "ld-" + UUID().uuidString.prefix(8)
        url = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func path(_ name: String) -> String {
        url.appending(path: name).path(percentEncoded: false)
    }

    /// Creates a file and returns its path.
    func file(_ name: String, containing data: Data) throws -> String {
        try data.write(to: url.appending(path: name))
        return path(name)
    }
}

/// Runs blocking code on its own thread, so that tests do not occupy the cooperative pool.
func onThread<Result: Sendable>(
    _ body: @escaping @Sendable () throws -> Result
) async throws -> Result {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread {
            continuation.resume(with: Swift.Result { try body() })
        }
    }
}

/// A connected pair: the client end and the end the server accepted.
struct ConnectedPair {
    let directory: TemporaryDirectory
    let server: UnixSocketServer
    let client: SocketConnection
    let accepted: SocketConnection

    init() async throws {
        let directory = try TemporaryDirectory()
        let server = try UnixSocketServer(directory: directory.url.appending(path: "s"))
        self.directory = directory
        self.server = server
        // The connection waits in the queue until it is accepted.
        client = try SocketConnection.connect(to: server.socketPath)
        accepted = try await onThread { try server.accept() }
    }
}

/// How many descriptors of this process refer to the file at `path`. Unlike the total number of
/// open descriptors, this is not disturbed by other tests running at the same time.
func openDescriptorCount(forFileAt path: String) -> Int {
    var expected = stat()
    guard stat(path, &expected) == 0 else { return -1 }
    return (0..<getdtablesize()).count { descriptor in
        var info = stat()
        return fstat(descriptor, &info) == 0
            && info.st_ino == expected.st_ino && info.st_dev == expected.st_dev
    }
}

func readAll(_ descriptor: OwnedDescriptor) -> Data {
    var buffer = [UInt8](repeating: 0, count: 4096)
    let count = pread(descriptor.rawValue, &buffer, buffer.count, 0)
    return Data(buffer.prefix(max(0, count)))
}
