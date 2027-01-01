import CryptoKit
import Foundation

/// What an access may do. "Status" and "models" belong to every access; transcribing audio files
/// is granted separately.
public enum AgentRight: String, Codable, Sendable, CaseIterable {
    case status
    case models
    case transcribe
}

/// The secret of one access: a random key the user copies into the setup of one program.
///
/// It is shown once, when the access is created. The app keeps only its digest.
public struct AccessKey: Sendable, Equatable {
    /// The helper tool reads the key from this environment variable and from nowhere else.
    public static let environmentVariable = "LOCDICT_ACCESS_KEY"
    private static let prefix = "ldk1_"

    public let text: String

    /// 256 random bits.
    public static func generate() -> AccessKey {
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let encoded = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return AccessKey(unchecked: prefix + encoded)
    }

    /// `nil` unless the text has the shape of a key.
    public init?(text: String) {
        let body = text.dropFirst(Self.prefix.count)
        guard text.hasPrefix(Self.prefix), body.count == 43,
            body.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        self.text = text
    }

    private init(unchecked text: String) {
        self.text = text
    }

    public var digest: Data { Self.digest(of: text) }

    static func digest(of text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }
}

/// One access the user created for one program.
public struct AccessGrant: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// The name the user gave it, for example the name of the program.
    public var name: String
    public var rights: Set<AgentRight>
    /// SHA-256 of the key. The key itself is not stored anywhere in the app.
    public var keyDigest: Data
    public var created: Date

    public init(id: UUID, name: String, rights: Set<AgentRight>, keyDigest: Data, created: Date) {
        self.id = id
        self.name = name
        self.rights = rights
        self.keyDigest = keyDigest
        self.created = created
    }

    /// A new access and its key. The key must be shown to the user now; it cannot be recovered.
    public static func create(name: String, mayTranscribe: Bool, now: Date = Date()) -> (grant: AccessGrant, key: AccessKey) {
        let key = AccessKey.generate()
        var rights: Set<AgentRight> = [.status, .models]
        if mayTranscribe { rights.insert(.transcribe) }
        return (AccessGrant(id: UUID(), name: name, rights: rights, keyDigest: key.digest, created: now), key)
    }

    public func allows(_ right: AgentRight) -> Bool { rights.contains(right) }
}

/// Where the accesses live. The interface asks again for every check, so that removing an
/// access takes effect at once.
public protocol AccessStore: Sendable {
    func grants() async -> [AccessGrant]
}

public enum AccessCheck {
    /// The access a key belongs to, or `nil`.
    ///
    /// Looks at every access and compares in constant time, so the answer time says nothing
    /// about how close a wrong key was.
    public static func grant(for key: String, among grants: [AccessGrant]) -> AccessGrant? {
        let digest = AccessKey.digest(of: key)
        var found: AccessGrant?
        for grant in grants where equal(grant.keyDigest, digest) {
            found = found ?? grant
        }
        return found
    }

    private static func equal(_ left: Data, _ right: Data) -> Bool {
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(left, right) { difference |= a ^ b }
        return difference == 0
    }
}
