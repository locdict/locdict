import Foundation
import Synchronization
import Testing

@testable import LocDictAgent

@Suite struct MCPServerTests {
    // MARK: Clients that open with `initialize`

    @Test(arguments: ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
    func confirmsAKnownVersion(version: String) async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1.2")
        let answer = try await server.ask(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(version)","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)

        #expect(answer["jsonrpc"] == "2.0")
        #expect(answer["id"] == 1)
        #expect(answer["result"]?["protocolVersion"] == .string(version))
        #expect(answer["result"]?["capabilities"] == ["tools": [:]])
        #expect(answer["result"]?["serverInfo"] == ["name": "helper", "version": "1.2"])
    }

    @Test(arguments: ["1999-01-01", "2026-07-28", ""])
    func offersItsNewestVersionWhenTheRequestedOneIsUnknown(version: String) async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")
        let answer = try await server.ask(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(version)"}}"#)
        #expect(answer["result"]?["protocolVersion"] == "2025-11-25")
    }

    @Test func answersPingEvenBeforeTheGreeting() async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")
        let answer = try await server.ask(#"{"jsonrpc":"2.0","id":"p-1","method":"ping"}"#)
        #expect(answer == ["jsonrpc": "2.0", "id": "p-1", "result": [:]])
    }

    // MARK: Clients that name the version in every request

    @Test func answersDiscover() async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1.2")
        let result = try #require(try await server.ask(modern("server/discover"))["result"])

        #expect(result["resultType"] == "complete")
        #expect(result["supportedVersions"] == ["2026-07-28"])
        #expect(result["capabilities"] == ["tools": [:]])
        #expect(result["_meta"]?["io.modelcontextprotocol/serverInfo"] == ["name": "helper", "version": "1.2"])
        #expect(result["ttlMs"] != nil)
        #expect(result["cacheScope"] != nil)
    }

    @Test func servesToolsWithoutAGreeting() async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")

        let list = try #require(try await server.ask(modern("tools/list"))["result"])
        #expect(list["resultType"] == "complete")
        #expect(list["ttlMs"] == 0)
        #expect(list["cacheScope"] == "private")
        #expect(list.toolNames.count == 3)

        let call = try await server.ask(modern("tools/call", #""name":"get_status""#))
        #expect(call["result"]?["resultType"] == "complete")
        #expect(call["result"]?["isError"] == false)
    }

    @Test func refusesAnUnknownVersionAndNamesItsOwn() async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")
        let answer = try await server.ask(modern("tools/list", version: "1900-01-01"))
        #expect(answer.errorCode == -32022)
        #expect(answer["error"]?["data"] == ["supported": ["2026-07-28"], "requested": "1900-01-01"])
    }

    @Test(arguments: [
        #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#,
    ])
    func refusesARequestWithoutTheRequiredMetadata(line: String) async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")
        #expect(try await server.ask(line).errorCode == -32602)
    }

    @Test func pingNoLongerExistsInTheNewVersion() async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")
        #expect(try await server.ask(modern("ping")).errorCode == -32601)
    }

    @Test(arguments: [
        // `initialize` does not exist for a client that names the new version in the request.
        (modern("initialize", #""protocolVersion":"2025-11-25""#), -32601),
        (#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#, -32602),
    ])
    func aRefusedGreetingOpensNothing(line: String, code: Int) async throws {
        let server = MCPServer(tools: ScriptedTools(), name: "helper", version: "1")
        #expect(try await server.ask(line).errorCode == code)
        #expect(try await server.ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#).errorCode == -32602)
    }

    // MARK: Tools

    @Test func listsOnlyToolsTheAccessMayUse() async throws {
        let all = try await initializedServer(ScriptedTools(rights: [.status, .models, .transcribe]))
        #expect(try await all.toolNames() == ["get_status", "list_models", "transcribe_audio_file"])

        let limited = try await initializedServer(ScriptedTools(rights: [.status, .models]))
        #expect(try await limited.toolNames() == ["get_status", "list_models"])
    }

    @Test(arguments: [AgentClientError.appUnavailable, .refused(.accessDenied)])
    func listsEveryToolWhenTheRightsAreUnknown(error: AgentClientError) async throws {
        let server = try await initializedServer(ScriptedTools(error: error))
        #expect(try await server.toolNames() == ["get_status", "list_models", "transcribe_audio_file"])
    }

    @Test func describesTheArguments() async throws {
        let server = try await initializedServer(ScriptedTools())
        let result = try await server.ask(#"{"jsonrpc":"2.0","id":5,"method":"tools/list"}"#)["result"]
        guard case .array(let tools) = result?["tools"] else {
            Issue.record("no list of tools")
            return
        }
        #expect(tools[0]["inputSchema"] == ["type": "object", "additionalProperties": false])
        #expect(tools[2]["inputSchema"]?["required"] == ["path"])
        #expect(tools[2]["inputSchema"]?["properties"]?["language"]?["type"] == "string")
        #expect(tools.allSatisfy { $0["description"]?.string?.isEmpty == false })
    }

    @Test func returnsStatusAndModels() async throws {
        let server = try await initializedServer(ScriptedTools())

        let status = try await server.call("get_status")
        #expect(status["isError"] == false)
        #expect(status.texts == [#"{"busy":false,"engine":"model-a","engineName":"Model A"}"#])

        let models = try await server.call("list_models")
        #expect(models.texts == [#"[{"id":"model-a","installed":true,"name":"Model A","selected":true}]"#])
    }

    @Test func returnsTheTranscribedText() async throws {
        let tools = ScriptedTools()
        let server = try await initializedServer(tools)
        let result = try await server.call("transcribe_audio_file", #"{"path":"/tmp/a \"b\".wav","language":"de"}"#)

        #expect(result["isError"] == false)
        #expect(result.texts.first == "First line.\n***")
        #expect(result.texts.last == "Transcribed 62 seconds of audio in 2 sections, 1 of them not recognized. Model: model-a.")
        #expect(tools.requests == [.init(path: "/tmp/a \"b\".wav", language: "de")])
    }

    @Test func oneSecondAndOneSectionAreNamedInTheSingular() {
        let summary = AgentSummary(sections: 1, gaps: 0, audioSeconds: 1.2, engine: "model-a")
        #expect(summary.line == "Transcribed 1 second of audio in 1 section, 0 of them not recognized. Model: model-a.")
    }

    @Test func anAbsurdLengthDoesNotCrash() {
        let summary = AgentSummary(sections: 1, gaps: 0, audioSeconds: 1e300, engine: "model-a")
        #expect(summary.line.hasPrefix("Transcribed 1"))
    }

    @Test(arguments: AgentErrorCode.allCases.map(AgentClientError.refused) + [
        .appUnavailable, .connectionLost, .noAnswer, .unexpectedReply, .cannotOpenFile(code: ENOENT),
    ])
    func errorsOfTheAppBecomeToolResults(error: AgentClientError) async throws {
        let server = try await initializedServer(ScriptedTools(error: error))
        let result = try await server.call("transcribe_audio_file", #"{"path":"/tmp/a.wav"}"#)
        #expect(result["isError"] == true)
        #expect(result.texts == [error.description])
        #expect(error.description.hasSuffix("."))
    }

    @Test(arguments: ["{}", #"{"path":7}"#, #"{"path":""}"#, #"{"path":"/tmp/a.wav","language":7}"#])
    func wrongArgumentsBecomeToolResults(arguments: String) async throws {
        let tools = ScriptedTools()
        let server = try await initializedServer(tools)
        #expect(try await server.call("transcribe_audio_file", arguments)["isError"] == true)
        #expect(tools.requests.isEmpty)
    }

    @Test func unknownToolIsAProtocolError() async throws {
        let server = try await initializedServer(ScriptedTools())
        let answer = try await server.ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"start_microphone"}}"#)
        #expect(answer.errorCode == -32602)
        #expect(answer["id"] == 2)
    }

    // MARK: Messages

    @Test func unknownMethod() async throws {
        let server = try await initializedServer(ScriptedTools())
        let answer = try await server.ask(#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)
        #expect(answer.errorCode == -32601)
        #expect(answer["id"] == 3)
    }

    @Test func unreadableLine() async throws {
        let server = try await initializedServer(ScriptedTools())
        let answer = try await server.ask(#"{"jsonrpc":"2.0","id":3,"#)
        #expect(answer.errorCode == -32700)
        #expect(answer["id"] == nil)
        // The server keeps working.
        #expect(try await server.toolNames().count == 3)
    }

    @Test(arguments: [
        #"{"jsonrpc":"2.0","id":3}"#,
        #"{"id":3,"method":"ping"}"#,
        #"{"jsonrpc":"1.0","id":3,"method":"ping"}"#,
        #"{"method":"notifications/cancelled","params":{"requestId":3}}"#,
        #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
        #"[{"jsonrpc":"2.0","id":3,"method":"ping"}]"#,
        "7",
    ])
    func invalidRequest(line: String) async throws {
        let server = try await initializedServer(ScriptedTools())
        #expect(try await server.ask(line).errorCode == -32600)
    }

    @Test(arguments: [
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":99}}"#,
        #"{"jsonrpc":"2.0","method":"something/unknown"}"#,
        #"{"jsonrpc":"2.0","id":1,"result":{}}"#,
        "",
    ])
    func staysSilent(line: String) async throws {
        let server = try await initializedServer(ScriptedTools())
        #expect(await server.receive(line).value == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLongTranscriptionBlocksNothingAndCanBeCancelled() async throws {
        let server = try await initializedServer(ScriptedTools(waits: true))
        let transcription = await server.receive(
            #"{"jsonrpc":"2.0","id":"long","method":"tools/call","params":{"name":"transcribe_audio_file","arguments":{"path":"/tmp/a.wav"}}}"#)

        #expect(try await server.ask(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)["result"] == [:])
        _ = await server.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"long"}}"#)
        // A cancelled request gets no answer.
        #expect(await transcription.value == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func servesUntilTheInputEnds() async throws {
        let server = MCPServer(tools: ScriptedTools(waits: true), name: "helper", version: "1")
        let (lines, input) = AsyncStream.makeStream(of: String.self)
        let written = Mutex<[String]>([])
        input.yield(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        input.yield(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        input.yield(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"transcribe_audio_file","arguments":{"path":"/tmp/a.wav"}}}"#)
        input.finish()

        // Returns although the transcription would never end by itself.
        await server.serve(lines) { line in written.withLock { $0.append(line) } }

        let answers = written.withLock(\.self)
        #expect(answers.count == 1)
        #expect(answers.allSatisfy { !$0.contains("\n") })
    }
}

// MARK: - Support

/// Tools without an app behind them.
private final class ScriptedTools: MCPTools {
    struct Request: Equatable {
        var path: String
        var language: String?
    }

    private let granted: [AgentRight]
    private let error: AgentClientError?
    private let waits: Bool
    private let received = Mutex<[Request]>([])

    var requests: [Request] { received.withLock(\.self) }

    init(rights: [AgentRight] = AgentRight.allCases, error: AgentClientError? = nil, waits: Bool = false) {
        granted = rights
        self.error = error
        self.waits = waits
    }

    func rights() async throws -> [AgentRight] {
        if let error { throw error }
        return granted
    }

    func status() async throws -> AgentStatus {
        if let error { throw error }
        return AgentStatus(engine: "model-a", engineName: "Model A", busy: false)
    }

    func models() async throws -> [AgentModel] {
        if let error { throw error }
        return [AgentModel(id: "model-a", name: "Model A", installed: true, selected: true)]
    }

    func transcribe(path: String, language: String?) async throws -> AgentTranscript {
        received.withLock { $0.append(Request(path: path, language: language)) }
        if waits { try await Task.sleep(for: .seconds(3600)) }
        if let error { throw error }
        return AgentTranscript(
            texts: [
                AgentText(index: 0, start: 0, end: 30, text: "First line."),
                AgentText(index: 1, start: 30, end: 61.7, text: "***", gap: true),
            ],
            summary: AgentSummary(sections: 2, gaps: 1, audioSeconds: 61.7, engine: "model-a"))
    }
}

private func initializedServer(_ tools: ScriptedTools) async throws -> MCPServer {
    let server = MCPServer(tools: tools, name: "helper", version: "1")
    _ = try await server.ask(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
    return server
}

/// A request in the form of version 2026-07-28.
private func modern(_ method: String, _ parameters: String = "", version: String = "2026-07-28") -> String {
    let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"\#(version)","io.modelcontextprotocol/clientCapabilities":{}}"#
    let params = parameters.isEmpty ? meta : parameters + "," + meta
    return #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{\#(params)}}"#
}

extension MCPServer {
    fileprivate func ask(_ line: String) async throws -> JSONValue {
        let answer = try #require(await receive(line).value)
        #expect(!answer.contains("\n"))
        return try JSONDecoder().decode(JSONValue.self, from: Data(answer.utf8))
    }

    fileprivate func toolNames() async throws -> [String] {
        try await ask(#"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#)["result"]?.toolNames ?? []
    }

    fileprivate func call(_ tool: String, _ arguments: String = "{}") async throws -> JSONValue {
        let answer = try await ask(
            #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#)
        return try #require(answer["result"])
    }
}

extension JSONValue {
    fileprivate var errorCode: Int? {
        guard case .integer(let code) = self["error"]?["code"] else { return nil }
        return code
    }

    fileprivate var toolNames: [String] { strings(in: "tools", "name") }
    /// The texts of a tool result.
    fileprivate var texts: [String] { strings(in: "content", "text") }

    private func strings(in list: String, _ key: String) -> [String] {
        guard case .array(let elements) = self[list] else { return [] }
        return elements.compactMap { $0[key]?.string }
    }
}
