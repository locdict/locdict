import Darwin
import Foundation
import Testing

@testable import LocDictAgent

@Suite struct UnixSocketServerTests {
    @Test func createsPrivateDirectoryAndSocket() throws {
        let directory = try TemporaryDirectory()
        let server = try UnixSocketServer(directory: directory.url.appending(path: "s"))

        #expect(try permissions(of: directory.path("s")) == 0o700)
        #expect(try permissions(of: server.socketPath) == 0o600)
    }

    @Test func rejectsPathThatIsTooLong() throws {
        let directory = try TemporaryDirectory()
        let name = String(repeating: "x", count: 104)
        let length = directory.path(name).utf8.count + "/agent.sock".utf8.count

        #expect(throws: TransportError.pathTooLong(length: length, limit: 103)) {
            try UnixSocketServer(directory: directory.url.appending(path: name))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path(name)))
    }

    @Test func rejectsDirectoryOpenToOthers() throws {
        let directory = try TemporaryDirectory()
        #expect(mkdir(directory.path("s"), 0o700) == 0)
        #expect(chmod(directory.path("s"), 0o755) == 0)

        #expect(throws: TransportError.unsafeDirectory) {
            try UnixSocketServer(directory: directory.url.appending(path: "s"))
        }
    }

    @Test(arguments: [URL.DirectoryHint.isDirectory, .notDirectory])
    func rejectsSymbolicLink(hint: URL.DirectoryHint) throws {
        let directory = try TemporaryDirectory()
        #expect(mkdir(directory.path("real"), 0o700) == 0)
        #expect(symlink(directory.path("real"), directory.path("s")) == 0)

        #expect(throws: TransportError.unsafeDirectory) {
            try UnixSocketServer(directory: directory.url.appending(path: "s", directoryHint: hint))
        }
    }

    @Test func rejectsSecondInstanceAndLeavesTheFirstWorking() async throws {
        let directory = try TemporaryDirectory()
        let location = directory.url.appending(path: "s")
        let server = try UnixSocketServer(directory: location)

        #expect(throws: TransportError.alreadyRunning) { try UnixSocketServer(directory: location) }

        let client = try SocketConnection.connect(to: server.socketPath)
        let accepted = try await onThread { try server.accept() }
        try client.send(Data("still here".utf8))
        #expect(try await onThread { try accepted.receive()?.payload } == Data("still here".utf8))
    }

    @Test func replacesSocketFileLeftBehindByACrash() throws {
        let directory = try TemporaryDirectory()
        let location = directory.url.appending(path: "s")
        #expect(mkdir(directory.path("s"), 0o700) == 0)
        let path = directory.path("s/agent.sock")
        do {
            // Bound and closed without being removed, which is what a killed process leaves.
            let abandoned = try SocketAddress.makeSocket()
            #expect(try SocketAddress.with(path: path) { bind(abandoned.rawValue, $0, $1) } == 0)
        }
        #expect(throws: TransportError.serverUnavailable) { try SocketConnection.connect(to: path) }

        let server = try UnixSocketServer(directory: location)
        _ = try SocketConnection.connect(to: server.socketPath)
    }

    @Test func closeWakesAcceptRemovesSocketAndAllowsRestart() async throws {
        let directory = try TemporaryDirectory()
        let location = directory.url.appending(path: "s")
        let server = try UnixSocketServer(directory: location)

        let waiting = Task { try await onThread { try server.accept() } }
        try await Task.sleep(for: .milliseconds(50))
        server.close()
        await #expect(throws: TransportError.serverClosed) { _ = try await waiting.value }
        #expect(throws: TransportError.serverUnavailable) {
            try SocketConnection.connect(to: server.socketPath)
        }

        // The old object still exists, and closing it again must not disturb the new server.
        let successor = try UnixSocketServer(directory: location)
        server.close()
        _ = try SocketConnection.connect(to: successor.socketPath)
    }

    @Test func dropsConnectionsFromOtherUsers() async throws {
        let directory = try TemporaryDirectory()
        // Pretend that only some other user is allowed, so that this process is the stranger.
        let server = try UnixSocketServer(
            directory: directory.url.appending(path: "s"), socketName: "agent.sock",
            allowedUser: geteuid() + 1)
        let client = try SocketConnection.connect(to: server.socketPath)

        let waiting = Task { try await onThread { try server.accept() } }
        #expect(try await onThread { try client.receive() } == nil)
        server.close()
        await #expect(throws: TransportError.serverClosed) { _ = try await waiting.value }
    }

    private func permissions(of path: String) throws -> mode_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw TransportError.current("lstat") }
        return info.st_mode & 0o777
    }
}

@Suite struct SocketConnectionTests {
    @Test func reportsThePeer() async throws {
        let pair = try await ConnectedPair()
        for peer in [pair.accepted.peer, pair.client.peer] {
            #expect(peer.userID == geteuid())
            #expect(peer.processID == getpid())
            #expect(peer.auditToken?.count == MemoryLayout<audit_token_t>.size)
        }
    }

    @Test func exchangesFramesInBothDirections() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted
        try pair.client.send(Data("first".utf8))
        try pair.client.send(Data())
        try pair.client.send(Data("third".utf8))

        for expected in ["first", "", "third"] {
            let frame = try #require(try await onThread { try accepted.receive() })
            #expect(frame.payload == Data(expected.utf8))
            #expect(frame.descriptor == nil)
        }

        try accepted.send(Data("reply".utf8))
        let client = pair.client
        #expect(try await onThread { try client.receive()?.payload } == Data("reply".utf8))
    }

    @Test func largestPayloadArrivesIntact() async throws {
        let pair = try await ConnectedPair()
        let (client, accepted) = (pair.client, pair.accepted)
        let payload = Data((0..<SocketFrame.maximumPayloadLength).map { UInt8(truncatingIfNeeded: $0 / 7) })

        async let sending: Void = onThread { try client.send(payload) }
        #expect(try await onThread { try accepted.receive()?.payload } == payload)
        try await sending
    }

    @Test func descriptorBelongsToItsFrameAndOutlivesTheFile() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted
        let content = Data("contents of the file".utf8)
        let path = try pair.directory.file("audio", containing: content)

        try pair.client.send(Data("before".utf8))
        try pair.client.send(Data("with file".utf8), descriptor: .openForReading(path: path))
        try pair.client.send(Data("after".utf8))
        try FileManager.default.removeItem(atPath: path)

        #expect(try await onThread { try accepted.receive() }?.descriptor == nil)
        // Looking at the connection must not lose the descriptor that is waiting there.
        #expect(!accepted.isPeerGone)
        let frame = try #require(try await onThread { try accepted.receive() })
        #expect(frame.payload == Data("with file".utf8))
        #expect(readAll(try #require(frame.descriptor)) == content)
        #expect(try await onThread { try accepted.receive() }?.descriptor == nil)
    }

    @Test func receivedDescriptorIsClosedWithItsFrame() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted
        let path = try pair.directory.file("audio", containing: Data("x".utf8))

        try pair.client.send(Data(), descriptor: .openForReading(path: path))
        #expect(openDescriptorCount(forFileAt: path) == 0)
        var frame = try await onThread { try accepted.receive() }
        #expect(frame?.descriptor != nil)
        #expect(openDescriptorCount(forFileAt: path) == 1)
        frame = nil
        #expect(openDescriptorCount(forFileAt: path) == 0)
    }

    @Test(arguments: [2, 254])
    func severalDescriptorsAreAllClosed(count: Int) async throws {
        let pair = try await ConnectedPair()
        let (client, accepted) = (pair.client, pair.accepted)
        let path = try pair.directory.file("audio", containing: Data("x".utf8))
        let file = try OwnedDescriptor.openForReading(path: path)

        try sendRaw([0, 0, 0, 1, 42], descriptors: Array(repeating: file.rawValue, count: count), over: client)
        await #expect(throws: TransportError.tooManyDescriptors) {
            try await onThread { try accepted.receive() }
        }
        #expect(openDescriptorCount(forFileAt: path) == 1)
        #expect(client.isPeerGone)
    }

    @Test func descriptorsSpreadOverOneFrameAreAllClosed() async throws {
        let pair = try await ConnectedPair()
        let (client, accepted) = (pair.client, pair.accepted)
        let path = try pair.directory.file("audio", containing: Data("x".utf8))
        let file = try OwnedDescriptor.openForReading(path: path)

        try sendRaw([0, 0, 0, 2], descriptors: [file.rawValue], over: client)
        try sendRaw([1, 2], descriptors: [file.rawValue], over: client)
        await #expect(throws: TransportError.tooManyDescriptors) {
            try await onThread { try accepted.receive() }
        }
        #expect(openDescriptorCount(forFileAt: path) == 1)
    }

    @Test func refusesToSendPayloadThatIsTooLarge() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted
        let limit = SocketFrame.maximumPayloadLength

        #expect(throws: TransportError.payloadTooLarge(length: limit + 1, limit: limit)) {
            try pair.client.send(Data(count: limit + 1))
        }
        // Nothing was sent, so the connection is still in order.
        try pair.client.send(Data("ok".utf8))
        #expect(try await onThread { try accepted.receive()?.payload } == Data("ok".utf8))
    }

    @Test func refusesToReceivePayloadThatIsTooLarge() async throws {
        let pair = try await ConnectedPair()
        let (client, accepted) = (pair.client, pair.accepted)
        let limit = SocketFrame.maximumPayloadLength

        try sendRaw([0, 1, 0, 1], over: client)
        await #expect(throws: TransportError.payloadTooLarge(length: limit + 1, limit: limit)) {
            try await onThread { try accepted.receive() }
        }
        #expect(client.isPeerGone)
    }

    @Test func idleTimeoutLeavesTheConnectionUsable() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted

        await #expect(throws: TransportError.timedOut) {
            try await onThread { try accepted.receive(idleTimeout: .milliseconds(30)) }
        }
        try pair.client.send(Data("late".utf8))
        #expect(try await onThread { try accepted.receive()?.payload } == Data("late".utf8))
    }

    @Test func tricklingClientRunsIntoTheFrameTimeout() async throws {
        let pair = try await ConnectedPair()
        let (client, accepted) = (pair.client, pair.accepted)

        // Announces 1000 bytes and sends one every 10 ms: never idle, but 10 s in total.
        async let trickle: Void = onThread {
            try sendRaw([0, 0, 3, 232], over: client)
            while !client.isPeerGone, (try? sendRaw([0], over: client)) != nil { usleep(10_000) }
        }
        let start = ContinuousClock.now
        await #expect(throws: TransportError.timedOut) {
            try await onThread { try accepted.receive(frameTimeout: .milliseconds(200)) }
        }
        #expect(ContinuousClock.now - start < .seconds(5))
        try await trickle
    }

    @Test func sendingToAClientThatDoesNotReadTimesOut() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted
        await #expect(throws: TransportError.timedOut) {
            try await onThread {
                while true {
                    try accepted.send(
                        Data(count: SocketFrame.maximumPayloadLength), timeout: .milliseconds(50))
                }
            }
        }
    }

    @Test func noticesThatThePeerIsGone() async throws {
        let directory = try TemporaryDirectory()
        let server = try UnixSocketServer(directory: directory.url.appending(path: "s"))
        var client: SocketConnection? = try .connect(to: server.socketPath)
        let accepted = try await onThread { try server.accept() }
        #expect(!accepted.isPeerGone)
        #expect(client != nil)

        client = nil

        #expect(accepted.isPeerGone)
        #expect(try await onThread { try accepted.receive() } == nil)
        // An error, not a signal that would end the process.
        await #expect(throws: TransportError.connectionClosed) {
            try await onThread { try accepted.send(Data("reply".utf8)) }
        }
    }

    @Test func senderStopsWaitingWhenThePeerGoes() async throws {
        let directory = try TemporaryDirectory()
        let server = try UnixSocketServer(directory: directory.url.appending(path: "s"))
        var client: SocketConnection? = try .connect(to: server.socketPath)
        let accepted = try await onThread { try server.accept() }
        #expect(client != nil)

        // More than the socket buffers hold, and nobody reads.
        let sending = Task {
            try await onThread {
                while true {
                    try accepted.send(
                        Data(count: SocketFrame.maximumPayloadLength), timeout: .seconds(30))
                }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        client = nil
        await #expect(throws: TransportError.connectionClosed) { try await sending.value }
    }

    @Test func noticesThatThePeerIsGoneDespiteUnreadBytes() async throws {
        let pair = try await ConnectedPair()
        try pair.client.send(Data("unread".utf8))
        #expect(!pair.accepted.isPeerGone)
        pair.client.shutdown()
        #expect(pair.accepted.isPeerGone)
    }

    @Test func connectionEndingInsideAFrameIsAnError() async throws {
        let pair = try await ConnectedPair()
        let (client, accepted) = (pair.client, pair.accepted)
        try sendRaw([0, 0, 0, 9, 1], over: client)
        client.shutdown()
        await #expect(throws: TransportError.connectionClosed) {
            try await onThread { try accepted.receive() }
        }
    }

    @Test func shutdownWakesAWaitingReceiver() async throws {
        let pair = try await ConnectedPair()
        let accepted = pair.accepted
        async let waiting = onThread { try accepted.receive(idleTimeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        accepted.shutdown()
        #expect(try await waiting == nil)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func openingAMissingFileFails() throws {
        let directory = try TemporaryDirectory()
        #expect(throws: TransportError.system(call: "open", code: ENOENT)) {
            try OwnedDescriptor.openForReading(path: directory.path("missing"))
        }
    }
}

/// Sends bytes as they are, bypassing the rules of `SocketConnection.send`.
private func sendRaw(_ bytes: [UInt8], descriptors: [Int32] = [], over connection: SocketConnection) throws {
    let count = bytes.withUnsafeBytes {
        DescriptorPassing.send($0, descriptors: descriptors, to: connection.socket.rawValue)
    }
    guard count == bytes.count else { throw TransportError.current("sendmsg") }
}
