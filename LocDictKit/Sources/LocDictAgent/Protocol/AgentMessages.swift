import Foundation

// The messages between the helper tool and the app. One JSON object per frame.
//
// A connection starts with `hello`. Everything else is answered only after `welcome`.
// A `transcribe` request carries the open audio file with its frame; the app never accepts a
// path. Fields the app does not know are ignored, so a path in a message has no effect.

/// What the helper tool sends to the app.
public enum AgentRequest: Sendable, Equatable {
    /// First message on every connection: the version of this format and the access key.
    case hello(version: Int, key: String)
    case status
    case models
    /// Transcribe the audio file whose open descriptor travels with this frame.
    /// `language` is a code such as "de", or `nil` for the language set in the app.
    case transcribe(language: String?)
    /// Stop the running transcription of this connection.
    case cancel
}

/// What the app answers.
public enum AgentReply: Sendable, Equatable {
    case welcome(version: Int, rights: [AgentRight])
    case status(AgentStatus)
    case models([AgentModel])
    /// The transcription was accepted. `text` messages follow, then `done` or `error`.
    case started
    case text(AgentText)
    case done(AgentSummary)
    /// The request was refused or the transcription ended early. After `accessDenied`,
    /// `versionMismatch`, `disconnected` and `tooManyConnections` the app closes the connection.
    case error(AgentErrorCode)
}

public struct AgentStatus: Codable, Sendable, Equatable {
    /// Identifier and name of the model the app would use, `nil` when none is ready.
    public var engine: String?
    public var engineName: String?
    /// A dictation or a transcription is running right now.
    public var busy: Bool

    public init(engine: String?, engineName: String?, busy: Bool) {
        self.engine = engine
        self.engineName = engineName
        self.busy = busy
    }
}

public struct AgentModel: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var installed: Bool
    public var selected: Bool

    public init(id: String, name: String, installed: Bool, selected: Bool) {
        self.id = id
        self.name = name
        self.installed = installed
        self.selected = selected
    }
}

/// The text of one section of the audio, in order.
public struct AgentText: Codable, Sendable, Equatable {
    public var index: Int
    /// Seconds from the start of the audio.
    public var start: Double
    public var end: Double
    public var text: String
    /// `true` when this section could not be recognized; `text` is then "***".
    public var gap: Bool

    public init(index: Int, start: Double, end: Double, text: String, gap: Bool = false) {
        self.index = index
        self.start = start
        self.end = end
        self.text = text
        self.gap = gap
    }
}

public struct AgentSummary: Codable, Sendable, Equatable {
    public var sections: Int
    public var gaps: Int
    public var audioSeconds: Double
    public var engine: String

    public init(sections: Int, gaps: Int, audioSeconds: Double, engine: String) {
        self.sections = sections
        self.gaps = gaps
        self.audioSeconds = audioSeconds
        self.engine = engine
    }
}

/// Why a request was refused. Fixed words; never text from the audio or from a file.
public enum AgentErrorCode: String, Codable, Sendable, CaseIterable {
    case versionMismatch = "version-mismatch"
    /// No key, an unknown key, or an access that was removed.
    case accessDenied = "access-denied"
    /// The access exists but does not include this.
    case rightMissing = "right-missing"
    case badRequest = "bad-request"
    case tooManyConnections = "too-many-connections"
    /// `transcribe` came without an open file.
    case fileMissing = "file-missing"
    /// What was handed over is not a readable regular file.
    case fileNotReadable = "file-not-readable"
    case fileTooLarge = "file-too-large"
    case audioTooLong = "audio-too-long"
    case audioUnsupported = "audio-unsupported"
    /// Another transcription is running; one at a time.
    case busy
    /// No model is ready in the app.
    case noEngine = "no-engine"
    case languageUnsupported = "language-unsupported"
    case timeLimit = "time-limit"
    case recognitionFailed = "recognition-failed"
    case cancelled
    /// The access was removed while the transcription was running. No further text is sent.
    case disconnected
}

/// Limits of the interface.
public struct AgentLimits: Sendable, Equatable {
    public var maximumFileBytes: Int64 = 2 << 30
    public var maximumAudioSeconds: TimeInterval = 4 * 60 * 60
    /// A transcription may run this long, waiting for dictations included.
    public var maximumRunSeconds: TimeInterval = 60 * 60
    public var maximumConnections = 8
    /// A connection that does not say `hello` within this time is dropped.
    public var helloSeconds: TimeInterval = 5

    public init() {}
    public static let standard = AgentLimits()
}

public enum AgentMessageError: Error, Equatable, Sendable {
    case malformed
}

// MARK: - JSON

private enum Key: String, CodingKey {
    case type, version, key, language, rights, status, models, text, summary, code
}

extension AgentRequest: Codable {
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        switch try values.decode(String.self, forKey: .type) {
        case "hello":
            self = .hello(version: try values.decode(Int.self, forKey: .version), key: try values.decode(String.self, forKey: .key))
        case "status": self = .status
        case "models": self = .models
        case "transcribe": self = .transcribe(language: try values.decodeIfPresent(String.self, forKey: .language))
        case "cancel": self = .cancel
        default: throw AgentMessageError.malformed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        switch self {
        case .hello(let version, let key):
            try values.encode("hello", forKey: .type)
            try values.encode(version, forKey: .version)
            try values.encode(key, forKey: .key)
        case .status: try values.encode("status", forKey: .type)
        case .models: try values.encode("models", forKey: .type)
        case .transcribe(let language):
            try values.encode("transcribe", forKey: .type)
            try values.encodeIfPresent(language, forKey: .language)
        case .cancel: try values.encode("cancel", forKey: .type)
        }
    }
}

extension AgentReply: Codable {
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        switch try values.decode(String.self, forKey: .type) {
        case "welcome":
            self = .welcome(
                version: try values.decode(Int.self, forKey: .version),
                rights: try values.decode([AgentRight].self, forKey: .rights))
        case "status": self = .status(try values.decode(AgentStatus.self, forKey: .status))
        case "models": self = .models(try values.decode([AgentModel].self, forKey: .models))
        case "started": self = .started
        case "text": self = .text(try values.decode(AgentText.self, forKey: .text))
        case "done": self = .done(try values.decode(AgentSummary.self, forKey: .summary))
        case "error": self = .error(try values.decode(AgentErrorCode.self, forKey: .code))
        default: throw AgentMessageError.malformed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        switch self {
        case .welcome(let version, let rights):
            try values.encode("welcome", forKey: .type)
            try values.encode(version, forKey: .version)
            try values.encode(rights, forKey: .rights)
        case .status(let status):
            try values.encode("status", forKey: .type)
            try values.encode(status, forKey: .status)
        case .models(let models):
            try values.encode("models", forKey: .type)
            try values.encode(models, forKey: .models)
        case .started: try values.encode("started", forKey: .type)
        case .text(let text):
            try values.encode("text", forKey: .type)
            try values.encode(text, forKey: .text)
        case .done(let summary):
            try values.encode("done", forKey: .type)
            try values.encode(summary, forKey: .summary)
        case .error(let code):
            try values.encode("error", forKey: .type)
            try values.encode(code, forKey: .code)
        }
    }
}

extension AgentProtocol {
    /// The bytes of one frame.
    public static func encode<Message: Encodable>(_ message: Message) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(message)
    }

    /// Reads one frame. Anything that is not a known message is `malformed`.
    public static func decode<Message: Decodable>(_ type: Message.Type, from data: Data) throws -> Message {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw AgentMessageError.malformed
        }
    }
}
