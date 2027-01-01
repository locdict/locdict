import Foundation

// The Model Context Protocol (MCP) over standard input and output: one JSON-RPC 2.0 message per
// line, nothing else on the output. Only what three tools need.
//
// Two generations of the protocol are in use, and both are served:
// - up to 2025-11-25, a client opens with `initialize` and the version applies from then on;
// - since 2026-07-28 there is no greeting: every request names its version in `_meta`.

/// What the tools do. The real one is `AgentClient`; errors become tool results.
public protocol MCPTools: Sendable {
    func rights() async throws -> [AgentRight]
    func status() async throws -> AgentStatus
    func models() async throws -> [AgentModel]
    func transcribe(path: String, language: String?) async throws -> AgentTranscript
}

public struct AgentTranscript: Sendable, Equatable {
    public var texts: [AgentText]
    public var summary: AgentSummary

    public init(texts: [AgentText], summary: AgentSummary) {
        self.texts = texts
        self.summary = summary
    }
}

public actor MCPServer {
    /// Versions without a greeting.
    static let modernVersions = ["2026-07-28"]
    /// Versions that open with `initialize`, newest first.
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private let tools: any MCPTools
    private let serverInfo: JSONValue
    private var isInitialized = false
    /// Requests that are still being worked on, so that they can be cancelled.
    private var running: [JSONValue: Task<String?, Never>] = [:]

    public init(tools: any MCPTools, name: String, version: String) {
        self.tools = tools
        serverInfo = ["name": .string(name), "version": .string(version)]
    }

    /// Serves until `lines` ends, i.e. the client has closed the input. Whatever still runs then
    /// is cancelled. `write` gets one line at a time but may be called from several tasks.
    public func serve(_ lines: AsyncStream<String>, write: @escaping @Sendable (String) -> Void) async {
        await withDiscardingTaskGroup { group in
            for await line in lines {
                let answer = receive(line)
                group.addTask {
                    if let answer = await answer.value { write(answer) }
                }
            }
            for task in running.values { task.cancel() }
        }
    }

    /// Takes one line. The task yields the line to answer with, or `nil` if there is none.
    /// Later lines may be handed over before it is finished.
    func receive(_ line: String) -> Task<String?, Never> {
        guard !line.allSatisfy(\.isWhitespace) else { return Self.answer(nil) }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else {
            return Self.answer(Self.failure(id: nil, .init(code: -32700, message: "Parse error")))
        }
        let id = message["id"]
        guard message["jsonrpc"] == "2.0", let method = message["method"]?.string else {
            // Answers are not expected, because this server never asks. They are ignored.
            if message["result"] != nil || message["error"] != nil { return Self.answer(nil) }
            return Self.answer(Self.failure(id: id, .init(code: -32600, message: "Invalid request")))
        }
        guard let id else {
            if method == "notifications/cancelled", let request = message["params"]?["requestId"] {
                running[request]?.cancel()
            }
            return Self.answer(nil)
        }
        guard id.isRequestID, running[id] == nil else {
            return Self.answer(Self.failure(id: id, .init(code: -32600, message: "Invalid request")))
        }

        do throws(RPCError) {
            let params = message["params"] ?? [:]
            let isModern = try isModernRequest(method: method, params: params)
            switch method {
            case "initialize" where !isModern:
                return Self.answer(success(id: id, try initialize(params), isModern: false))
            case "ping" where !isModern: return Self.answer(success(id: id, [:], isModern: false))
            case "server/discover" where isModern: return Self.answer(success(id: id, Self.discovery, isModern: true))
            case "tools/list": return run(id: id, isModern: isModern) { await self.listTools() }
            case "tools/call":
                let call = try ToolCall(params)
                return run(id: id, isModern: isModern) { await self.perform(call) }
            default: throw RPCError(code: -32601, message: "Method not found")
            }
        } catch {
            return Self.answer(Self.failure(id: id, error))
        }
    }

    // MARK: - Versions

    /// Decides which generation a request belongs to.
    private func isModernRequest(method: String, params: JSONValue) throws(RPCError) -> Bool {
        let prefix = "io.modelcontextprotocol/"
        guard let version = params["_meta"]?[prefix + "protocolVersion"] else {
            // The greeting and `ping` are the only things an older client may send first.
            if isInitialized || method == "initialize" || method == "ping" { return false }
            throw RPCError(code: -32602, message: "The protocol version is missing in _meta")
        }
        guard let name = version.string, Self.modernVersions.contains(name) else {
            throw RPCError(
                code: -32022, message: "Unsupported protocol version",
                data: ["supported": .array(Self.modernVersions.map(JSONValue.string)), "requested": version])
        }
        guard case .object = params["_meta"]?[prefix + "clientCapabilities"] else {
            throw RPCError(code: -32602, message: "The client capabilities are missing in _meta")
        }
        return true
    }

    private func initialize(_ params: JSONValue) throws(RPCError) -> JSONValue {
        guard let requested = params["protocolVersion"]?.string else {
            throw RPCError(code: -32602, message: "The protocol version is missing")
        }
        isInitialized = true
        let version = Self.legacyVersions.contains(requested) ? requested : Self.legacyVersions[0]
        return [
            "protocolVersion": .string(version),
            "capabilities": Self.capabilities,
            "serverInfo": serverInfo,
        ]
    }

    private static let capabilities: JSONValue = ["tools": [:]]

    private static let discovery: JSONValue = [
        "supportedVersions": .array(modernVersions.map(JSONValue.string)),
        "capabilities": capabilities,
        "ttlMs": 3_600_000,
        "cacheScope": "public",
    ]

    // MARK: - Tools

    private func listTools() async -> JSONValue {
        // Without an answer from the app (not running yet, interface off, key refused), the rights
        // are unknown. All tools are listed then: an agent that started before the app does not
        // miss one for the rest of its session, and calling one tells the agent what is wrong.
        // Whether a call is allowed is decided by the app alone.
        let rights = (try? await tools.rights()) ?? AgentRight.allCases
        return [
            "tools": .array(Tool.allCases.filter { rights.contains($0.right) }.map(\.definition)),
            // The rights can change at any time in the app.
            "ttlMs": 0,
            "cacheScope": "private",
        ]
    }

    private func perform(_ call: ToolCall) async -> JSONValue {
        do {
            switch call.tool {
            case .status: return Self.toolResult([try Self.json(await tools.status())])
            case .models: return Self.toolResult([try Self.json(await tools.models())])
            case .transcribe:
                guard let path = call.arguments["path"]?.string, !path.isEmpty else {
                    return Self.toolResult(["The argument \"path\" is missing or not a text."], isError: true)
                }
                let language = call.arguments["language"] ?? .null
                guard language == .null || language.string != nil else {
                    return Self.toolResult(["The argument \"language\" is not a text."], isError: true)
                }
                let result = try await tools.transcribe(path: path, language: language.string)
                return Self.toolResult([result.texts.map(\.text).joined(separator: "\n"), result.summary.line])
            }
        } catch let error as AgentClientError {
            return Self.toolResult([error.description], isError: true)
        } catch {
            return Self.toolResult(["The request failed."], isError: true)
        }
    }

    private static func toolResult(_ texts: [String], isError: Bool = false) -> JSONValue {
        [
            "content": .array(texts.map { ["type": "text", "text": .string($0)] }),
            "isError": .bool(isError),
        ]
    }

    private static func json(_ value: some Encodable) throws -> String {
        String(decoding: try AgentProtocol.encode(value), as: UTF8.self)
    }

    // MARK: - Answers

    /// Works on a request in the background. A cancelled request gets no answer.
    private func run(
        id: JSONValue, isModern: Bool, _ body: @escaping @Sendable () async -> JSONValue
    ) -> Task<String?, Never> {
        let task = Task<String?, Never> {
            let result = await body()
            running[id] = nil
            return Task.isCancelled ? nil : success(id: id, result, isModern: isModern)
        }
        running[id] = task
        return task
    }

    private static func answer(_ line: String?) -> Task<String?, Never> {
        Task { line }
    }

    private func success(id: JSONValue, _ result: JSONValue, isModern: Bool) -> String {
        var result = result
        if isModern {
            result["resultType"] = "complete"
            result["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
        }
        return Self.line(["jsonrpc": "2.0", "id": id, "result": result])
    }

    /// MCP leaves the `id` out where plain JSON-RPC would send `null`.
    private static func failure(id: JSONValue?, _ error: RPCError) -> String {
        var content: JSONValue = ["code": .integer(error.code), "message": .string(error.message)]
        content["data"] = error.data
        var message: JSONValue = ["jsonrpc": "2.0", "error": content]
        if let id, id.isRequestID { message["id"] = id }
        return line(message)
    }

    private static func line(_ message: JSONValue) -> String {
        // Encoding these values cannot fail: there are no numbers like infinity among them.
        // The encoder escapes line breaks, so the result is always a single line.
        (try? json(message)) ?? #"{"error":{"code":-32603,"message":"Internal error"},"jsonrpc":"2.0"}"#
    }
}

private struct RPCError: Error {
    var code: Int
    var message: String
    var data: JSONValue?
}

private struct ToolCall: Sendable {
    let tool: Tool
    let arguments: JSONValue

    init(_ params: JSONValue) throws(RPCError) {
        guard let name = params["name"]?.string else {
            throw RPCError(code: -32602, message: "The name of the tool is missing")
        }
        guard let tool = Tool(rawValue: name) else {
            throw RPCError(code: -32602, message: "Unknown tool")
        }
        self.tool = tool
        arguments = params["arguments"] ?? [:]
    }
}

/// The tools as the agent sees them. The texts are fixed and only state what a tool does and
/// returns.
private enum Tool: String, CaseIterable {
    case status = "get_status"
    case models = "list_models"
    case transcribe = "transcribe_audio_file"

    var right: AgentRight {
        switch self {
        case .status: .status
        case .models: .models
        case .transcribe: .transcribe
        }
    }

    var definition: JSONValue {
        let title: JSONValue
        let description: JSONValue
        var schema: JSONValue = ["type": "object", "additionalProperties": false]
        switch self {
        case .status:
            title = "Status"
            description = "Returns whether the dictation app LocDict is busy and which speech model it uses, as JSON."
        case .models:
            title = "Speech models"
            description = "Returns the speech models of the dictation app LocDict, as JSON: id, name, installed, selected."
        case .transcribe:
            title = "Transcribe audio file"
            description = """
                Transcribes a local audio file on this Mac with the speech model selected in LocDict. \
                Returns the recognized text, one line per section with speech, followed by a summary. \
                Sections that could not be recognized appear as "***".
                """
            schema["properties"] = [
                "path": ["type": "string", "description": "Absolute path of the audio file."],
                "language": [
                    "type": "string",
                    "description": "Language spoken in the recording, as a code of two or three letters without a region, such as \"en\" or \"de\". Default: the language set in LocDict.",
                ],
            ]
            schema["required"] = ["path"]
        }
        return ["name": .string(rawValue), "title": title, "description": description, "inputSchema": schema]
    }
}

extension AgentSummary {
    /// One line about a finished transcription, without any of its text.
    var line: String {
        // Not converted to `Int`: that would crash on a number too large for it.
        let seconds = String(format: "%.0f", audioSeconds.rounded())
        return "Transcribed \(seconds) \(seconds == "1" ? "second" : "seconds") of audio in \(sections) "
            + "\(sections == 1 ? "section" : "sections"), \(gaps) of them not recognized. Model: \(engine)."
    }
}

// MARK: - JSON

/// Any JSON value.
enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// The member of an object; `nil` for everything else. Setting works on objects only.
    subscript(key: String) -> JSONValue? {
        get {
            guard case .object(let members) = self else { return nil }
            return members[key]
        }
        set {
            guard case .object(var members) = self else { return }
            members[key] = newValue
            self = .object(members)
        }
    }

    var string: String? {
        guard case .string(let text) = self else { return nil }
        return text
    }

    /// MCP allows texts and whole numbers as `id`, but not `null`.
    var isRequestID: Bool {
        switch self {
        case .string, .integer: true
        default: false
        }
    }
}

extension JSONValue: Codable {
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
        } else if let integer = try? value.decode(Int.self) {
            self = .integer(integer)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let string = try? value.decode(String.self) {
            self = .string(string)
        } else if let array = try? value.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = .object(try value.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .integer(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements) { _, last in last })
    }
}
