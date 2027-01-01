import Foundation
import Synchronization
import Testing

@testable import LocDictAgent

@Suite(.timeLimit(.minutes(1))) struct AgentClientTests {
    @Test func signsInAndReportsTheRights() async throws {
        let app = try FakeApp { _, _ in [] }
        #expect(try await app.client.rights() == AgentRight.allCases)
        #expect(app.requests == [.hello(version: AgentProtocol.version, key: app.key.text)])
    }

    @Test func asksForStatusAndModels() async throws {
        let status = AgentStatus(engine: "model-a", engineName: "Model A", busy: true)
        let models = [AgentModel(id: "model-a", name: "Model A", installed: true, selected: false)]
        let app = try FakeApp { request, _ in
            request == .status ? [.status(status)] : [.models(models)]
        }
        #expect(try await app.client.status() == status)
        #expect(try await app.client.models() == models)
        #expect(app.requests.filter { $0 == .status || $0 == .models } == [.status, .models])
    }

    @Test func handsTheOpenFileOverAndReturnsTheTextInOrder() async throws {
        let content = Data("not really audio".utf8)
        let arrived = Mutex<Data?>(nil)
        let texts = (0..<3).map { AgentText(index: $0, start: Double($0), end: Double($0 + 1), text: "Part \($0)") }
        let summary = AgentSummary(sections: 3, gaps: 0, audioSeconds: 3, engine: "model-a")
        let app = try FakeApp { _, file in
            arrived.withLock { $0 = file.map(readAll) }
            return [.started] + texts.map(AgentReply.text) + [.done(summary)]
        }
        let path = try app.directory.file("a.wav", containing: content)

        let received = Mutex<[AgentText]>([])
        let result = try await app.client.transcribe(file: AgentClient.openFile(path: path), language: "de") { text in
            received.withLock { $0.append(text) }
        }

        #expect(result == summary)
        #expect(received.withLock(\.self) == texts)
        #expect(arrived.withLock(\.self) == content)
        #expect(app.requests.last == .transcribe(language: "de"))
        // The app may still be busy letting go of its copy.
        while openDescriptorCount(forFileAt: path) > 0 { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func refusedKey() async throws {
        let app = try FakeApp(greeting: .error(.accessDenied)) { _, _ in [] }
        await #expect(throws: AgentClientError.refused(.accessDenied)) { try await app.client.status() }
        // Nothing but the greeting was sent.
        #expect(app.requests.count == 1)
    }

    @Test func refusalInTheMiddleOfATranscription() async throws {
        let app = try FakeApp { _, _ in
            [.started, .text(AgentText(index: 0, start: 0, end: 1, text: "Part")), .error(.disconnected)]
        }
        let path = try app.directory.file("a.wav", containing: Data("x".utf8))
        await #expect(throws: AgentClientError.refused(.disconnected)) {
            try await app.client.transcribe(path: path, language: nil)
        }
    }

    @Test func appIsNotRunning() async throws {
        let directory = try TemporaryDirectory()
        let client = AgentClient(key: .generate(), socketPath: directory.path("none"))
        await #expect(throws: AgentClientError.appUnavailable) { try await client.status() }
    }

    @Test func appGoesAwayWithoutAnswering() async throws {
        let app = try FakeApp(closesAfterAnswers: true) { _, _ in [] }
        await #expect(throws: AgentClientError.connectionLost) { try await app.client.status() }
    }

    @Test func appDoesNotAnswer() async throws {
        let app = try FakeApp { _, _ in [] }
        let client = AgentClient(key: app.key, socketPath: app.socketPath, replyTimeout: .milliseconds(200))
        await #expect(throws: AgentClientError.noAnswer) { try await client.status() }
    }

    @Test func appOfAnotherVersion() async throws {
        let app = try FakeApp(greeting: .welcome(version: 99, rights: [])) { _, _ in [] }
        await #expect(throws: AgentClientError.unexpectedReply) { try await app.client.rights() }
    }

    @Test func cancellingClosesTheConnection() async throws {
        let app = try FakeApp { _, _ in [.started, .text(AgentText(index: 0, start: 0, end: 1, text: "Part"))] }
        let path = try app.directory.file("a.wav", containing: Data("x".utf8))
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let client = app.client
        let task = Task {
            try await client.transcribe(file: AgentClient.openFile(path: path), language: nil) { _ in signal.yield() }
        }
        for await _ in started { break }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        await app.waitUntilDisconnected()
    }
}

@Suite(.timeLimit(.minutes(1))) struct HelperToolTests {
    @Test(arguments: [["status"], ["models"], ["mcp"], ["transcribe", "a.wav"]])
    func needsAKey(arguments: [String]) async {
        let run = await HelperRun(arguments)
        #expect(run.code == 1)
        #expect(run.output.isEmpty)
        #expect(run.messages.contains { $0.contains(AccessKey.environmentVariable) })
    }

    @Test func rejectsAnIncompleteKeyWithoutRepeatingIt() async {
        let run = await HelperRun(["status"], environment: [AccessKey.environmentVariable: "ldk1_short"])
        #expect(run.code == 1)
        #expect(!run.messages.joined().contains("ldk1_short"))
    }

    @Test func helpAndVersionNeedNoKey() async {
        let help = await HelperRun(["--help"])
        #expect(help.code == 0)
        #expect(help.output.joined().contains("helper transcribe <file>"))
        #expect(help.messages.isEmpty)

        let version = await HelperRun(["--version"])
        #expect(version.code == 0)
        #expect(version.output.first?.hasPrefix("helper ") == true)
    }

    @Test(arguments: [
        [], ["record"], ["status", "now"], ["transcribe"], ["transcribe", "a", "b"],
        ["transcribe", "a", "--language"], ["transcribe", "a", "--key", "x"],
    ])
    func wrongUsage(arguments: [String]) async {
        let run = await HelperRun(arguments)
        #expect(run.code == 2)
        #expect(run.output.isEmpty)
        #expect(!run.messages.isEmpty)
    }

    @Test func aMissingFileNeverReachesTheApp() async throws {
        let app = try FakeApp { _, _ in [] }
        let run = await HelperRun(["transcribe", app.directory.path("none.wav")], environment: app.environment)
        #expect(run.code == 1)
        #expect(run.messages.joined().contains("No such file or directory"))
        #expect(app.requests.isEmpty)
    }

    @Test func printsOnlyTheTextToStandardOutput() async throws {
        let app = try FakeApp { _, _ in
            [
                .started, .text(AgentText(index: 0, start: 0, end: 1, text: "One.")),
                .text(AgentText(index: 1, start: 1, end: 2, text: "Two.")),
                .done(AgentSummary(sections: 2, gaps: 0, audioSeconds: 2, engine: "model-a")),
            ]
        }
        let path = try app.directory.file("a.wav", containing: Data("x".utf8))
        let run = await HelperRun(["transcribe", path, "--language", "en"], environment: app.environment)
        #expect(run.code == 0)
        #expect(run.output == ["One.", "Two."])
        #expect(run.messages.count == 1)
        #expect(app.requests.last == .transcribe(language: "en"))
    }

    @Test func reportsAnAppThatIsNotRunning() async throws {
        let directory = try TemporaryDirectory()
        let run = await HelperRun(["status"], environment: [
            AccessKey.environmentVariable: AccessKey.generate().text,
            AgentEndpoint.socketVariable: directory.path("none"),
        ])
        #expect(run.code == 1)
        #expect(run.messages == ["helper: " + AgentClientError.appUnavailable.description])
    }

    @Test func servesAnAgentFromInputToApp() async throws {
        let app = try FakeApp { _, _ in [] }
        let run = await HelperRun(["mcp"], environment: app.environment, input: [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#,
        ])
        #expect(run.code == 0)
        #expect(run.output.count == 1)
        #expect(run.messages.isEmpty)
    }
}

// MARK: - Support

/// One run of the tool with recorded output.
private struct HelperRun {
    let code: Int32
    let output: [String]
    let messages: [String]

    init(_ arguments: [String], environment: [String: String] = [:], input: [String] = []) async {
        let output = Lines()
        let messages = Lines()
        code = await HelperTool.run(
            arguments: ["/somewhere/helper"] + arguments, environment: environment,
            streams: HelperStreams(
                input: {
                    AsyncStream { continuation in
                        for line in input { continuation.yield(line) }
                        continuation.finish()
                    }
                },
                output: output.add, message: messages.add))
        self.output = output.all
        self.messages = messages.all
    }

    private final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock(\.self) }
        @Sendable func add(_ line: String) { lines.withLock { $0.append(line) } }
    }
}

/// Stands in for the app: a real socket with prepared answers.
private final class FakeApp: Sendable {
    typealias Answers = @Sendable (AgentRequest, OwnedDescriptor?) -> [AgentReply]

    let directory: TemporaryDirectory
    let key = AccessKey.generate()
    private let server: UnixSocketServer
    private let log = Log()

    private final class Log: Sendable {
        let requests = Mutex<[AgentRequest]>([])
        let disconnected = AsyncStream.makeStream(of: Void.self)
    }

    var socketPath: String { server.socketPath }
    var requests: [AgentRequest] { log.requests.withLock(\.self) }
    var client: AgentClient { AgentClient(key: key, environment: environment) }
    var environment: [String: String] {
        [AccessKey.environmentVariable: key.text, AgentEndpoint.socketVariable: socketPath]
    }

    init(
        greeting: AgentReply = .welcome(version: AgentProtocol.version, rights: AgentRight.allCases),
        closesAfterAnswers: Bool = false, answers: @escaping Answers
    ) throws {
        directory = try TemporaryDirectory()
        server = try UnixSocketServer(directory: directory.url.appending(path: "s"))
        Thread.detachNewThread { [server, log] in
            while let connection = try? server.accept() {
                Thread.detachNewThread {
                    while let frame = try? connection.receive(idleTimeout: .seconds(30)),
                        let request = try? AgentProtocol.decode(AgentRequest.self, from: frame.payload)
                    {
                        log.requests.withLock { $0.append(request) }
                        var replies = [greeting]
                        var isGreeting = true
                        if case .hello = request {} else {
                            replies = answers(request, frame.descriptor)
                            isGreeting = false
                        }
                        for reply in replies {
                            guard let payload = try? AgentProtocol.encode(reply) else { return }
                            try? connection.send(payload)
                        }
                        if closesAfterAnswers, !isGreeting { break }
                    }
                    connection.shutdown()
                    log.disconnected.continuation.yield()
                }
            }
        }
    }

    deinit {
        server.close()
    }

    /// Returns once the client has closed a connection.
    func waitUntilDisconnected() async {
        for await _ in log.disconnected.stream { return }
    }
}
