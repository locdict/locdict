import Darwin
import Foundation
import Synchronization
import Testing

@testable import LocDictAgent

@Suite(.timeLimit(.minutes(1))) struct SocketChannelTests {
    @Test func receiveTimesOutAndTheChannelStaysUsable() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted)

        await #expect(throws: TransportError.timedOut) { try await channel.receive(timeout: 0.03) }

        try pair.client.send(Data("late".utf8))
        #expect(try await channel.receive(timeout: 5)?.payload == Data("late".utf8))
    }

    @Test(arguments: [nil, TimeInterval.infinity, .greatestFiniteMagnitude])
    func waitsWithoutLimit(timeout: TimeInterval?) async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted)

        async let frame = channel.receive(timeout: timeout)
        try await Task.sleep(for: .milliseconds(50))
        try pair.client.send(Data("at last".utf8))
        #expect(try await frame?.payload == Data("at last".utf8))
    }

    @Test func closeWakesAWaitingReceive() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted)

        async let frame = channel.receive(timeout: 30)
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        channel.close()
        channel.close()

        #expect(try await frame == nil)
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(try await channel.receive(timeout: 30) == nil)
        await #expect(throws: TransportError.connectionClosed) { try await channel.send(Data()) }
    }

    /// Whoever returns from `close` first: from then on the other side must see the end.
    @Test func closingTwiceAtOnceReturnsOnlyWhenTheConnectionIsShutDown() async throws {
        for _ in 0..<300 {
            let pair = try await ConnectedPair()
            let channel = SocketChannel(pair.accepted)
            let client = pair.client
            let ready = Counter()
            let seen = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        try await onThread {
                            ready.increment()
                            while ready.value < 2 {}
                            channel.close()
                            return client.isPeerGone
                        }
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(seen == [true, true])
        }
    }

    /// Disconnecting an access closes its channel. What is still waiting to be sent stays here.
    @Test func closeStopsMessagesThatWaitForTheOtherSideToRead() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted, sendTimeout: .seconds(30))
        let client = pair.client
        // More than the buffers hold, so that these wait.
        let sends = (0..<20).map { _ in
            Task { try await channel.send(Data(count: SocketFrame.maximumPayloadLength)) }
        }
        let last = Task {
            try await Task.sleep(for: .milliseconds(20))
            try await channel.send(Data("text".utf8))
        }
        try await Task.sleep(for: .milliseconds(100))
        channel.close()

        var received: [Data] = []
        while let frame = try? await next(client) { received.append(frame) }
        #expect(received.count < sends.count)
        #expect(!received.contains(Data("text".utf8)))
        await #expect(throws: TransportError.connectionClosed) { try await last.value }
    }

    @Test func closeInTheMiddleOfAFrameIsNotAnError() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted)

        async let frame = channel.receive(timeout: 30)
        // Announces nine bytes and sends one.
        #expect(send(pair.client.socket.rawValue, [0, 0, 0, 9, 1] as [UInt8], 5, 0) == 5)
        try await Task.sleep(for: .milliseconds(50))
        channel.close()
        #expect(try await frame == nil)
    }

    @Test func receiveEndsWhenTheOtherSideCloses() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted)

        async let frame = channel.receive(timeout: nil)
        try await Task.sleep(for: .milliseconds(50))
        pair.client.shutdown()
        #expect(try await frame == nil)
    }

    @Test func sendGivesUpWhenNobodyReads() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted, sendTimeout: .milliseconds(100))

        await #expect(throws: TransportError.timedOut) {
            while true { try await channel.send(Data(count: SocketFrame.maximumPayloadLength)) }
        }
    }

    @Test func sendsWhileAReceiveIsWaiting() async throws {
        let pair = try await ConnectedPair()
        let channel = SocketChannel(pair.accepted)
        let client = pair.client

        async let frame = channel.receive(timeout: 30)
        try await Task.sleep(for: .milliseconds(50))
        try await channel.send(Data("news".utf8))
        #expect(try await onThread { try client.receive()?.payload } == Data("news".utf8))
        channel.close()
        #expect(try await frame == nil)
    }

    /// Many more waiting connections than there are threads for Swift concurrency.
    @Test func waitingChannelsDoNotOccupyTheCooperativePool() async throws {
        let pairs = try await withThrowingTaskGroup(of: ConnectedPair.self) { group in
            for _ in 0..<40 { group.addTask { try await ConnectedPair() } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        let channels = pairs.map { SocketChannel($0.accepted) }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for channel in channels {
                group.addTask { try await channel.receive(timeout: 30) == nil }
            }
            try await Task.sleep(for: .milliseconds(100))
            for channel in channels { channel.close() }
            for try await ended in group { #expect(ended) }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct AgentListenerTests {
    @Test func answersMessages() async throws {
        let directory = try TemporaryDirectory()
        let listener = AgentListener(directory: directory.url.appending(path: "s"), handler: echo)
        try listener.start()

        let client = try connect(to: listener)
        for text in ["first", "second"] {
            try client.send(Data(text.utf8))
            #expect(try await next(client) == Data(text.utf8))
        }
        await listener.stop()
    }

    @Test func handsOverAnOpenFile() async throws {
        let directory = try TemporaryDirectory()
        let content = Data("contents of the file".utf8)
        let path = try directory.file("audio", containing: content)
        let listener = AgentListener(directory: directory.url.appending(path: "s")) { channel in
            guard let file = try? await channel.receive(timeout: 5)?.descriptor else { return }
            try? await channel.send(readAll(file))
        }
        try listener.start()

        let client = try connect(to: listener)
        try client.send(Data("read this".utf8), descriptor: .openForReading(path: path))
        #expect(try await next(client) == content)
        #expect(try await next(client) == nil)
        #expect(await eventually { openDescriptorCount(forFileAt: path) == 0 })
        await listener.stop()
    }

    @Test func refusesConnectionsAboveTheLimit() async throws {
        let directory = try TemporaryDirectory()
        var limits = AgentLimits()
        limits.maximumConnections = 2
        let listener = AgentListener(
            directory: directory.url.appending(path: "s"), limits: limits, handler: echo)
        try listener.start()

        var served: [SocketConnection] = []
        for _ in 0..<2 {
            let client = try connect(to: listener)
            try client.send(Data("in".utf8))
            #expect(try await next(client) == Data("in".utf8))
            served.append(client)
        }

        // Like the helper tool: connect, say hello, read the answer. The pause gives a listener
        // that closes too early the time to do so.
        let refusal = AgentReply.error(.tooManyConnections)
        let surplus = try connect(to: listener)
        try await Task.sleep(for: .milliseconds(50))
        try surplus.send(Data("hello".utf8))
        let reply = try #require(try await next(surplus))
        #expect(try AgentProtocol.decode(AgentReply.self, from: reply) == refusal)
        #expect(try await next(surplus) == nil)

        // A client that says nothing is told as well, and does not stay either.
        let silent = try connect(to: listener)
        let silentReply = try #require(try await next(silent))
        #expect(try AgentProtocol.decode(AgentReply.self, from: silentReply) == refusal)
        #expect(try await next(silent) == nil)

        // The end of one connection makes room for another, and the others are undisturbed.
        served.removeFirst().shutdown()
        #expect(
            await eventually {
                guard let client = try? connect(to: listener) else { return false }
                try? client.send(Data("again".utf8))
                return (try? await next(client)) == Data("again".utf8)
            })
        try served[0].send(Data("still here".utf8))
        #expect(try await next(served[0]) == Data("still here".utf8))
        await listener.stop()
    }

    @Test func aFloodOfConnectionsDoesNotPileUp() async throws {
        let directory = try TemporaryDirectory()
        var limits = AgentLimits()
        limits.maximumConnections = 1
        let listener = AgentListener(
            directory: directory.url.appending(path: "s"), limits: limits, handler: echo)
        try listener.start()
        let path = try #require(listener.socketPath)

        var clients: [SocketConnection] = []
        for _ in 0..<40 {
            // The queue of the listening socket is short, so it may be full for a moment.
            #expect(
                await eventually {
                    guard let client = try? SocketConnection.connect(to: path) else { return false }
                    clients.append(client)
                    return true
                })
        }
        // One served, eight refused with an answer, one listening.
        #expect(await eventually { openSocketCount(boundTo: path) <= 10 })
        await listener.stop()
    }

    @Test func socketExistsOnlyWhileRunning() async throws {
        let directory = try TemporaryDirectory()
        // The parent folder does not exist yet either.
        let location = directory.url.appending(path: "p/s")
        let path = directory.path("p/s/agent.sock")
        let listener = AgentListener(directory: location, handler: echo)

        #expect(!listener.isRunning && listener.socketPath == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path("p")))
        await listener.stop()

        for _ in 0..<2 {
            try listener.start()
            #expect(listener.isRunning && listener.socketPath == path)
            #expect(FileManager.default.fileExists(atPath: path))
            let client = try connect(to: listener)
            try client.send(Data("hello".utf8))
            #expect(try await next(client) == Data("hello".utf8))

            await listener.stop()
            #expect(!listener.isRunning && listener.socketPath == nil)
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(try await next(client) == nil)
        }
    }

    @Test func stopEndsRunningHandlers() async throws {
        let directory = try TemporaryDirectory()
        let (started, ended) = (Counter(), Counter())
        let listener = AgentListener(directory: directory.url.appending(path: "s")) { channel in
            let isReader = started.increment() <= 2
            if isReader {
                _ = try? await channel.receive(timeout: nil)
            } else {
                // Busy with something else than its connection, like a long transcription.
                try? await Task.sleep(for: .seconds(600))
            }
            ended.increment()
        }
        try listener.start()
        let clients = try (0..<4).map { _ in try connect(to: listener) }
        #expect(await eventually { started.value == 4 })

        let start = ContinuousClock.now
        async let other: Void = listener.stop()
        await listener.stop()
        #expect(ended.value == 4)
        #expect(ContinuousClock.now - start < .seconds(20))
        await other
        for client in clients { #expect(try await next(client) == nil) }
    }

    @Test func secondListenerOnTheSameFolderFails() async throws {
        let directory = try TemporaryDirectory()
        let location = directory.url.appending(path: "s")
        let first = AgentListener(directory: location, handler: echo)
        let second = AgentListener(directory: location, handler: echo)
        try first.start()

        #expect(throws: TransportError.alreadyRunning) { try second.start() }
        #expect(throws: TransportError.alreadyRunning) { try first.start() }
        #expect(!second.isRunning)
        await second.stop()

        let client = try connect(to: first)
        try client.send(Data("undisturbed".utf8))
        #expect(try await next(client) == Data("undisturbed".utf8))

        await first.stop()
        try second.start()
        await second.stop()
    }

    @Test func droppingTheListenerRemovesTheSocket() async throws {
        let directory = try TemporaryDirectory()
        var listener: AgentListener? = AgentListener(
            directory: directory.url.appending(path: "s"), handler: echo)
        try listener?.start()
        let client = try connect(to: try #require(listener))

        listener = nil
        #expect(!FileManager.default.fileExists(atPath: directory.path("s/agent.sock")))
        #expect(try await next(client) == nil)
    }

    @Test func manyShortConnectionsLeaveNoDescriptorsBehind() async throws {
        let directory = try TemporaryDirectory()
        let file = try directory.file("audio", containing: Data("x".utf8))
        let listener = AgentListener(directory: directory.url.appending(path: "s"), handler: echo)
        try listener.start()
        let path = try #require(listener.socketPath)
        #expect(openSocketCount(boundTo: path) == 1)

        for number in 0..<200 {
            do {
                let client = try connect(to: listener)
                try client.send(Data("\(number)".utf8), descriptor: .openForReading(path: file))
                // Every other client leaves without waiting for its answer.
                if number.isMultiple(of: 2) {
                    #expect(try await next(client) == Data("\(number)".utf8))
                }
            }
            // Wait, because the next one could otherwise be one too many.
            #expect(await eventually { openSocketCount(boundTo: path) == 1 })
        }

        #expect(await eventually { openDescriptorCount(forFileAt: file) == 0 })
        await listener.stop()
        #expect(await eventually { openSocketCount(boundTo: path) == 0 })
    }

    @Test func failingAcceptDoesNotSpin() async throws {
        let calls = Counter()
        let start = ContinuousClock.now
        try await onThread {
            acceptConnections(
                from: {
                    if calls.increment() > 3 { throw TransportError.serverClosed }
                    throw TransportError.system(call: "accept", code: EMFILE)
                }, retryPause: 0.05, admit: { _ in })
        }
        #expect(calls.value == 4)
        #expect(ContinuousClock.now - start >= .milliseconds(150))
    }
}

// MARK: - Support

/// Sends everything back until the connection ends.
@Sendable private func echo(_ channel: any AgentChannel) async {
    while let frame = try? await channel.receive(timeout: 30) {
        try? await channel.send(frame.payload)
    }
}

private func connect(to listener: AgentListener) throws -> SocketConnection {
    try SocketConnection.connect(to: try #require(listener.socketPath))
}

/// The next message at the client's end; `nil` when the listener has closed the connection.
private func next(_ client: SocketConnection) async throws -> Data? {
    try await onThread { try client.receive(idleTimeout: .seconds(20))?.payload }
}

/// How many sockets of this process belong to the server at `path`: the listening one and the
/// accepted ones, not the clients. Not disturbed by other tests running at the same time.
private func openSocketCount(boundTo path: String) -> Int {
    // The system hands out the lowest free number, and the table may have a million places.
    (0..<min(getdtablesize(), 4096)).count { descriptor in
        var address = sockaddr_un()
        var length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard result == 0, address.sun_family == sa_family_t(AF_UNIX) else { return false }
        return withUnsafeBytes(of: &address.sun_path) { bytes in
            Data(bytes.prefix { $0 != 0 }) == Data(path.utf8)
        }
    }
}

private final class Counter: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    @discardableResult func increment() -> Int {
        count.withLock {
            $0 += 1
            return $0
        }
    }
}
