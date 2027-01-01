import Darwin
import Foundation

/// Who is at the other end of a connection, as reported by the system.
///
/// This is the process that opened the connection, i.e. the helper tool, not the program that
/// started the helper tool.
public struct PeerIdentity: Sendable, Equatable {
    public let userID: uid_t
    public let groupID: gid_t
    /// `nil` if the process is already gone.
    public let processID: pid_t?
    /// The raw `audit_token_t`, in the form `SecCodeCopyGuestWithAttributes` expects. Unlike the
    /// process number it cannot be confused with a later process. `nil` if the process is gone.
    public let auditToken: Data?

    init(socket: Int32) throws {
        var userID: uid_t = 0
        var groupID: gid_t = 0
        guard getpeereid(socket, &userID, &groupID) == 0 else {
            throw TransportError.current("getpeereid")
        }
        self.userID = userID
        self.groupID = groupID

        var processID: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        let hasProcess = getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &processID, &length) == 0
        self.processID = hasProcess && processID > 0 ? processID : nil

        var token = audit_token_t()
        length = socklen_t(MemoryLayout<audit_token_t>.size)
        let hasToken = getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0
        auditToken = hasToken ? withUnsafeBytes(of: &token) { Data($0) } : nil
    }
}

/// One message on the socket: opaque bytes and at most one open file.
public struct SocketFrame: Sendable {
    public static let maximumPayloadLength = 64 * 1024

    public let payload: Data
    /// Closed automatically when the last reference goes away.
    public let descriptor: OwnedDescriptor?
}

/// A connected Unix socket that exchanges frames.
///
/// Wire format: payload length (4 bytes, big endian), then the payload. A descriptor travels
/// with the first bytes of its frame.
///
/// All calls block. At most one thread may send and one may receive at a time; `shutdown()` and
/// `isPeerGone` may be used from any thread.
public final class SocketConnection: Sendable {
    public let peer: PeerIdentity
    let socket: OwnedDescriptor

    /// Connects to the server of the current user.
    public static func connect(to path: String) throws -> SocketConnection {
        let socket = try SocketAddress.makeSocket()
        let result = try SocketAddress.with(path: path) {
            Darwin.connect(socket.rawValue, $0, $1)
        }
        guard result == 0 else {
            // ENOENT: never started or closed. ECONNREFUSED: file left over from a crash.
            if errno == ENOENT || errno == ECONNREFUSED { throw TransportError.serverUnavailable }
            throw TransportError.current("connect")
        }
        return try SocketConnection(connected: socket, allowedUser: geteuid())
    }

    init(connected socket: OwnedDescriptor, allowedUser: uid_t) throws {
        // Fails if the peer is already gone. That must not be ignored: without this option,
        // writing to a closed connection would terminate the whole process.
        var enabled: Int32 = 1
        let length = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(socket.rawValue, SOL_SOCKET, SO_NOSIGPIPE, &enabled, length) == 0 else {
            throw TransportError.current("setsockopt")
        }
        // Waiting happens only in `Readiness.wait`, where a deadline applies.
        guard fcntl(socket.rawValue, F_SETFL, O_NONBLOCK) == 0 else {
            throw TransportError.current("fcntl")
        }
        peer = try PeerIdentity(socket: socket.rawValue)
        guard peer.userID == allowedUser else { throw TransportError.foreignUser }
        self.socket = socket
    }

    /// Sends one frame within `timeout`. The caller keeps its own reference to `descriptor` and
    /// may drop it as soon as this returns.
    ///
    /// After an error other than `.payloadTooLarge`, the connection is shut down.
    public func send(
        _ payload: Data, descriptor: OwnedDescriptor? = nil, timeout: Duration = .seconds(10)
    ) throws {
        guard payload.count <= SocketFrame.maximumPayloadLength else {
            throw TransportError.payloadTooLarge(
                length: payload.count, limit: SocketFrame.maximumPayloadLength)
        }
        var bytes = withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) }
        bytes.append(payload)
        let deadline = ContinuousClock.now + timeout

        try shuttingDownOnError {
            var sent = 0
            while sent < bytes.count {
                try Readiness.wait(for: POLLOUT, on: socket.rawValue, until: deadline)
                let attached = sent == 0 ? descriptor.map { [$0.rawValue] } ?? [] : []
                let count = withExtendedLifetime(descriptor) {
                    bytes.withUnsafeBytes {
                        DescriptorPassing.send(
                            UnsafeRawBufferPointer(rebasing: $0[sent...]), descriptors: attached,
                            to: socket.rawValue)
                    }
                }
                if count < 0 {
                    try throwUnlessTransient("sendmsg")
                } else {
                    sent += count
                }
            }
        }
    }

    /// Receives one frame. Returns `nil` if the other end closed the connection between frames.
    ///
    /// - Parameters:
    ///   - idleTimeout: How long to wait for a frame to begin; `nil` waits without limit. If it
    ///     expires, the connection remains usable.
    ///   - frameTimeout: How long the whole frame may take once it has begun, no matter how
    ///     steadily bytes keep trickling in.
    ///
    /// After any other error the connection is shut down, because the position in the byte
    /// stream is lost. Descriptors received up to then are closed.
    public func receive(
        idleTimeout: Duration? = .seconds(5), frameTimeout: Duration = .seconds(5)
    ) throws -> SocketFrame? {
        let idleDeadline = idleTimeout.map { ContinuousClock.now + $0 }
        try Readiness.wait(for: POLLIN, on: socket.rawValue, until: idleDeadline)
        let deadline = ContinuousClock.now + frameTimeout

        return try shuttingDownOnError {
            var descriptors: [OwnedDescriptor] = []
            guard let header = try read(4, descriptors: &descriptors, until: deadline) else {
                return nil
            }
            let length = header.reduce(0) { $0 << 8 | Int($1) }
            guard length <= SocketFrame.maximumPayloadLength else {
                throw TransportError.payloadTooLarge(
                    length: length, limit: SocketFrame.maximumPayloadLength)
            }
            guard let payload = try read(length, descriptors: &descriptors, until: deadline) else {
                throw TransportError.connectionClosed
            }
            return SocketFrame(payload: payload, descriptor: descriptors.first)
        }
    }

    /// Whether the other end has closed the connection (or its sending side). Does not wait and
    /// takes nothing off the socket; meant to be asked between two steps of a longer job.
    public var isPeerGone: Bool {
        // Also reports a peer that left behind unread bytes, which peeking alone would miss.
        var entry = pollfd(fd: socket.rawValue, events: Int16(POLLIN), revents: 0)
        if poll(&entry, 1, 0) > 0, Int32(entry.revents) & (POLLHUP | POLLERR | POLLNVAL) != 0 {
            return true
        }
        var byte: UInt8 = 0
        let count = recv(socket.rawValue, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if count < 0 { return errno != EAGAIN && errno != EINTR }
        return count == 0
    }

    /// Ends the connection in both directions and wakes up a thread waiting in `send` or
    /// `receive`.
    ///
    /// The other end sees the end of the stream at once, but its attempts to send fail reliably
    /// only when the descriptor is closed, which happens when the last reference goes away. So
    /// let go of a connection after shutting it down.
    public func shutdown() {
        _ = Darwin.shutdown(socket.rawValue, SHUT_RDWR)
    }

    /// Reads exactly `count` bytes; `nil` if the connection ended before the first one.
    private func read(
        _ count: Int, descriptors: inout [OwnedDescriptor], until deadline: Readiness.Deadline
    ) throws -> Data? {
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            try Readiness.wait(for: POLLIN, on: socket.rawValue, until: deadline)
            let received = try data.withUnsafeMutableBytes {
                try DescriptorPassing.receive(
                    into: UnsafeMutableRawBufferPointer(rebasing: $0[filled...]),
                    descriptors: &descriptors, from: socket.rawValue)
            }
            // Give up at once instead of collecting: a client could fill the descriptor table.
            guard descriptors.count <= 1 else { throw TransportError.tooManyDescriptors }
            if received < 0 {
                try throwUnlessTransient("recvmsg")
            } else if received == 0 {
                if filled == 0 { return nil }
                throw TransportError.connectionClosed
            } else {
                filled += received
            }
        }
        return data
    }

    private func throwUnlessTransient(_ call: String) throws {
        switch errno {
        case EINTR, EAGAIN: return
        case EPIPE, ECONNRESET, ENOTCONN: throw TransportError.connectionClosed
        default: throw TransportError.current(call)
        }
    }

    private func shuttingDownOnError<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch {
            shutdown()
            throw error
        }
    }
}
