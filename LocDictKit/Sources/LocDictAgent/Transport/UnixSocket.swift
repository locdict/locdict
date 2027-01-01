import Darwin
import Foundation
import Synchronization

// Building blocks of the local socket: errors, descriptor ownership, addresses, descriptor
// passing, waiting with a deadline, and the server. The connection is in SocketConnection.swift.
//
// Everything here blocks the calling thread. Call it from a dedicated thread, never from the
// main thread or a Swift concurrency task.

/// What can go wrong on the local socket. Carries no message contents.
public enum TransportError: Error, Equatable, Sendable {
    /// The socket path does not fit into a Unix socket address.
    case pathTooLong(length: Int, limit: Int)
    /// The socket directory is a symbolic link, belongs to someone else, or is open to others.
    case unsafeDirectory
    /// Another server instance already owns this directory.
    case alreadyRunning
    /// No server is listening at this path.
    case serverUnavailable
    /// The other end belongs to a different user.
    case foreignUser
    /// The server was closed while (or before) waiting for a connection.
    case serverClosed
    /// The other end went away in the middle of a message.
    case connectionClosed
    case timedOut
    case payloadTooLarge(length: Int, limit: Int)
    /// More than one descriptor arrived with a message. All of them have been closed.
    case tooManyDescriptors
    /// Any other failed system call.
    case system(call: String, code: Int32)

    /// Call this directly after the failed call, before anything else can change `errno`.
    static func current(_ call: String) -> TransportError {
        .system(call: call, code: errno)
    }
}

/// An open file descriptor that is closed when the last reference goes away.
public final class OwnedDescriptor: Sendable {
    /// Valid only while this object is alive.
    public let rawValue: Int32

    /// Takes over an open descriptor. Nobody else may close it afterwards.
    public init(adopting rawValue: Int32) {
        self.rawValue = rawValue
        _ = fcntl(rawValue, F_SETFD, FD_CLOEXEC)
    }

    /// Opens a file for reading, on behalf of the calling process.
    ///
    /// `O_NONBLOCK` keeps the call from hanging on a named pipe; it has no effect on regular files.
    public static func openForReading(path: String) throws -> OwnedDescriptor {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw TransportError.current("open") }
        return OwnedDescriptor(adopting: descriptor)
    }

    deinit {
        close(rawValue)
    }
}

/// Unix socket addresses.
enum SocketAddress {
    /// `sun_path` holds 104 bytes including the terminating zero.
    static let maximumPathLength = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    static func checkLength(of path: String) throws {
        let length = path.utf8.count
        guard length <= maximumPathLength else {
            throw TransportError.pathTooLong(length: length, limit: maximumPathLength)
        }
    }

    static func with<Result>(
        path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
    ) throws -> Result {
        try checkLength(of: path)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    static func makeSocket() throws -> OwnedDescriptor {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw TransportError.current("socket") }
        return OwnedDescriptor(adopting: descriptor)
    }
}

/// Waiting for a descriptor, bounded by a deadline. `nil` waits without limit.
enum Readiness {
    typealias Deadline = ContinuousClock.Instant

    static func wait(for events: Int32, on descriptor: Int32, until deadline: Deadline?) throws {
        var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while true {
            var milliseconds: Int32 = -1
            if let deadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                // Checked even if data is ready: a peer that trickles bytes must not go on forever.
                guard remaining > .zero else { throw TransportError.timedOut }
                milliseconds = Int32(min(remaining / .milliseconds(1), 1_000_000).rounded(.up))
            }
            let count = poll(&entry, 1, milliseconds)
            if count > 0 { return }
            if count < 0, errno != EINTR { throw TransportError.current("poll") }
        }
    }
}

/// `sendmsg`/`recvmsg` with `SCM_RIGHTS`.
///
/// Swift does not import the `CMSG_` macros, so the layout is computed here. Darwin aligns
/// control messages to 4 bytes.
enum DescriptorPassing {
    /// The kernel installs every descriptor it delivers, even those that do not fit into the
    /// receive buffer, and those would stay open without anyone knowing their numbers. One
    /// `sendmsg` carries at most 254, so this buffer always shows all of them.
    private static let receiveCapacity = 512

    private static let headerLength = align(MemoryLayout<cmsghdr>.size)
    private static let descriptorSize = MemoryLayout<Int32>.size

    private static func align(_ length: Int) -> Int { (length + 3) & ~3 }

    /// One `sendmsg`. Returns its result; on -1, `errno` is set.
    static func send(
        _ bytes: UnsafeRawBufferPointer, descriptors: [Int32], to socket: Int32
    ) -> Int {
        let length = headerLength + descriptors.count * descriptorSize
        var control = [UInt8](repeating: 0, count: descriptors.isEmpty ? 0 : align(length))
        var vector = iovec(
            iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
        return control.withUnsafeMutableBytes { control in
            withUnsafeMutablePointer(to: &vector) { vector in
                var message = msghdr()
                message.msg_iov = vector
                message.msg_iovlen = 1
                if !descriptors.isEmpty {
                    let header = cmsghdr(
                        cmsg_len: socklen_t(length), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS)
                    control.storeBytes(of: header, as: cmsghdr.self)
                    for (index, descriptor) in descriptors.enumerated() {
                        control.storeBytes(
                            of: descriptor, toByteOffset: headerLength + index * descriptorSize,
                            as: Int32.self)
                    }
                    message.msg_control = control.baseAddress
                    message.msg_controllen = socklen_t(control.count)
                }
                return sendmsg(socket, &message, 0)
            }
        }
    }

    /// One `recvmsg`. Returns its result; on -1, `errno` is set. Descriptors that arrive are
    /// owned by `descriptors` right away. Data must never be fetched in any other way
    /// (`read`, `recv`), because descriptors attached to it would be handled out of our sight.
    static func receive(
        into buffer: UnsafeMutableRawBufferPointer, descriptors: inout [OwnedDescriptor],
        from socket: Int32
    ) throws -> Int {
        var control = [UInt8](repeating: 0, count: headerLength + receiveCapacity * descriptorSize)
        var vector = iovec(iov_base: buffer.baseAddress, iov_len: buffer.count)
        var message = msghdr()
        let count = control.withUnsafeMutableBytes { control in
            withUnsafeMutablePointer(to: &vector) { vector in
                message.msg_iov = vector
                message.msg_iovlen = 1
                message.msg_control = control.baseAddress
                message.msg_controllen = socklen_t(control.count)
                return recvmsg(socket, &message, 0)
            }
        }
        guard count >= 0 else { return count }

        control.withUnsafeBytes { control in
            let used = min(Int(message.msg_controllen), control.count)
            var offset = 0
            while offset + headerLength <= used {
                let header = control.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
                let length = min(Int(header.cmsg_len), used - offset)
                guard length >= headerLength else { break }
                if header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS {
                    for index in 0..<(length - headerLength) / descriptorSize {
                        let position = offset + headerLength + index * descriptorSize
                        let descriptor = control.loadUnaligned(fromByteOffset: position, as: Int32.self)
                        descriptors.append(OwnedDescriptor(adopting: descriptor))
                    }
                }
                offset += align(length)
            }
        }
        // Does not happen with this buffer size; if it ever does, the message is not trusted.
        guard message.msg_flags & MSG_CTRUNC == 0 else { throw TransportError.tooManyDescriptors }
        return count
    }
}

/// Listens on a Unix socket inside a private directory of the current user.
///
/// The directory (0700) keeps other users out; the socket file itself is 0600. A lock file
/// decides which instance owns the directory. The system releases the lock when a process dies,
/// so a socket file left over from a crash can be removed safely by whoever holds the lock.
public final class UnixSocketServer: Sendable {
    public static let defaultSocketName = "agent.sock"

    /// Path clients connect to.
    public let socketPath: String

    private let lock: OwnedDescriptor
    private let listener: OwnedDescriptor
    private let wakeReader: OwnedDescriptor
    private let wakeWriter: OwnedDescriptor
    private let allowedUser: uid_t
    private let isClosed = Mutex(false)

    /// Creates `directory` if needed (its parent must exist) and starts listening.
    public convenience init(
        directory: URL, socketName: String = UnixSocketServer.defaultSocketName
    ) throws {
        try self.init(directory: directory, socketName: socketName, allowedUser: geteuid())
    }

    /// `allowedUser` can be changed only by tests.
    init(directory: URL, socketName: String, allowedUser: uid_t) throws {
        // `lstat` would follow a symbolic link if the path ended with a slash.
        var directoryPath = directory.path(percentEncoded: false)
        while directoryPath.count > 1, directoryPath.hasSuffix("/") { directoryPath.removeLast() }
        let path = directoryPath + "/" + socketName
        try SocketAddress.checkLength(of: path)

        try Self.preparePrivateDirectory(directoryPath)
        lock = try Self.acquireLock(path: path + ".lock")

        guard unlink(path) == 0 || errno == ENOENT else { throw TransportError.current("unlink") }

        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { throw TransportError.current("pipe") }
        wakeReader = OwnedDescriptor(adopting: pipeEnds[0])
        wakeWriter = OwnedDescriptor(adopting: pipeEnds[1])

        let listener = try SocketAddress.makeSocket()
        // Non-blocking, so that a client that vanishes between `poll` and `accept` cannot block us.
        guard fcntl(listener.rawValue, F_SETFL, O_NONBLOCK) == 0 else {
            throw TransportError.current("fcntl")
        }
        let bound = try SocketAddress.with(path: path) { bind(listener.rawValue, $0, $1) }
        guard bound == 0 else { throw TransportError.current("bind") }
        // Until `listen`, every connection attempt is refused, so there is no window in which
        // the socket is reachable with wider permissions.
        guard chmod(path, 0o600) == 0 else {
            let error = TransportError.current("chmod")
            unlink(path)
            throw error
        }
        guard listen(listener.rawValue, 16) == 0 else {
            let error = TransportError.current("listen")
            unlink(path)
            throw error
        }

        self.listener = listener
        self.allowedUser = allowedUser
        socketPath = path
    }

    deinit {
        close()
    }

    /// Waits for the next connection from the current user. Connections from other users, and
    /// clients that are already gone, are dropped without returning.
    ///
    /// Throws `.serverClosed` once `close()` has been called, from whatever thread. The caller
    /// limits how many connections it serves at the same time.
    public func accept() throws -> SocketConnection {
        while true {
            var entries = [
                pollfd(fd: wakeReader.rawValue, events: Int16(POLLIN), revents: 0),
                pollfd(fd: listener.rawValue, events: Int16(POLLIN), revents: 0),
            ]
            guard poll(&entries, nfds_t(entries.count), -1) >= 0 else {
                if errno == EINTR { continue }
                throw TransportError.current("poll")
            }
            guard entries[0].revents == 0 else { throw TransportError.serverClosed }

            let descriptor = Darwin.accept(listener.rawValue, nil, nil)
            guard descriptor >= 0 else {
                if [EINTR, EAGAIN, ECONNABORTED].contains(errno) { continue }
                throw TransportError.current("accept")
            }
            let socket = OwnedDescriptor(adopting: descriptor)
            if let connection = try? SocketConnection(connected: socket, allowedUser: allowedUser) {
                return connection
            }
        }
    }

    /// Stops listening, removes the socket file and lets another instance take over.
    /// Connections that were already accepted stay open.
    public func close() {
        isClosed.withLock { isClosed in
            guard !isClosed else { return }
            isClosed = true
            // The descriptors themselves stay open until `deinit`: closing them while another
            // thread waits on them could hit an unrelated descriptor with the same number.
            unlink(socketPath)
            _ = flock(lock.rawValue, LOCK_UN)
            var byte: UInt8 = 1
            _ = write(wakeWriter.rawValue, &byte, 1)
        }
    }

    private static func preparePrivateDirectory(_ path: String) throws {
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
            throw TransportError.current("mkdir")
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw TransportError.current("lstat") }
        guard info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(),
            info.st_mode & 0o777 == 0o700
        else { throw TransportError.unsafeDirectory }
    }

    private static func acquireLock(path: String) throws -> OwnedDescriptor {
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw TransportError.current("open") }
        let lock = OwnedDescriptor(adopting: descriptor)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw TransportError.alreadyRunning }
            throw TransportError.current("flock")
        }
        return lock
    }
}
