import Foundation
import Synchronization

/// The command line tool that agents and other programs start. It only passes requests on to the
/// app; the one thing it does itself is opening the audio file.
public enum HelperTool {
    private static let failure: Int32 = 1
    private static let wrongUsage: Int32 = 2

    /// - Parameter arguments: As in `CommandLine.arguments`, the name of the tool first.
    /// - Returns: The exit code: 0, 1 (failed) or 2 (wrong usage).
    public static func run(arguments: [String], environment: [String: String]) async -> Int32 {
        await run(arguments: arguments, environment: environment, streams: .standard)
    }

    static func run(arguments: [String], environment: [String: String], streams: HelperStreams) async -> Int32 {
        let name = URL(filePath: arguments.first ?? "locdict").lastPathComponent
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

        let command: Command
        do {
            command = try Command(arguments.dropFirst())
        } catch {
            streams.message("\(name): \(error.text)\nTry \"\(name) --help\".")
            return wrongUsage
        }
        switch command {
        case .help:
            streams.output(usage(name: name))
            return 0
        case .version:
            streams.output("\(name) \(version) (interface version \(AgentProtocol.version))")
            return 0
        case .status, .models, .transcribe, .mcp:
            break
        }

        guard let text = environment[AccessKey.environmentVariable], !text.isEmpty else {
            streams.message("""
                \(name): no access key. Create an access for this program in the settings of LocDict \
                and pass its key in the environment variable \(AccessKey.environmentVariable).
                """)
            return failure
        }
        guard let key = AccessKey(text: text) else {
            streams.message("\(name): \(AccessKey.environmentVariable) does not contain a complete access key.")
            return failure
        }

        let client = AgentClient(key: key, environment: environment)
        do {
            switch command {
            case .help, .version: break
            case .status:
                let status = try await client.status()
                streams.output("model: \(status.engineName ?? status.engine ?? "none ready")")
                streams.output("busy: \(status.busy ? "yes" : "no")")
            case .models:
                for model in try await client.models() {
                    let notes = [model.installed ? "installed" : nil, model.selected ? "selected" : nil].compactMap(\.self)
                    streams.output(([model.id, model.name] + notes).joined(separator: "\t"))
                }
            case .transcribe(let path, let language):
                let summary = try await client.transcribe(file: AgentClient.openFile(path: path), language: language) {
                    streams.output($0.text)
                }
                streams.message(summary.line)
            case .mcp:
                await MCPServer(tools: client, name: name, version: version).serve(streams.input(), write: streams.output)
            }
            return 0
        } catch {
            let reason = (error as? AgentClientError)?.description ?? "The request failed."
            streams.message("\(name): \(reason)")
            return failure
        }
    }

    private static func usage(name: String) -> String {
        """
        Usage:
          \(name) status                                  Show whether LocDict is busy and which model it uses.
          \(name) models                                  List the speech models.
          \(name) transcribe <file> [--language <code>]   Transcribe an audio file; the text goes to standard output.
          \(name) mcp                                     Serve an AI agent over standard input and output (MCP).
          \(name) --help | --version

        LocDict must be running, with its interface for programs switched on. The key of the access is read
        from the environment variable \(AccessKey.environmentVariable).
        """
    }
}

extension AgentClient: MCPTools {
    public func transcribe(path: String, language: String?) async throws -> AgentTranscript {
        let collected = TextCollector()
        let summary = try await transcribe(file: Self.openFile(path: path), language: language) { collected.add($0) }
        return AgentTranscript(texts: collected.texts, summary: summary)
    }
}

private final class TextCollector: Sendable {
    private let state = Mutex<[AgentText]>([])
    var texts: [AgentText] { state.withLock(\.self) }
    func add(_ text: AgentText) { state.withLock { $0.append(text) } }
}

/// Where the tool reads and writes. Tests replace it.
struct HelperStreams: Sendable {
    var input: @Sendable () -> AsyncStream<String>
    /// Writes one line to standard output.
    var output: @Sendable (String) -> Void
    /// Writes one line for people to standard error.
    var message: @Sendable (String) -> Void

    static let standard: HelperStreams = {
        let output = LineWriter(.standardOutput)
        let messages = LineWriter(.standardError)
        return HelperStreams(input: standardInputLines, output: output.write, message: messages.write)
    }()

    /// Reads on a thread of its own, because reading blocks. Only real line breaks separate
    /// messages, which rules out `FileHandle.bytes.lines`.
    private static func standardInputLines() -> AsyncStream<String> {
        AsyncStream { continuation in
            Thread.detachNewThread {
                while let line = readLine() { continuation.yield(line) }
                continuation.finish()
            }
        }
    }
}

/// Writes whole lines, one after the other, without buffering.
private final class LineWriter: Sendable {
    private let handle: Mutex<FileHandle>

    init(_ handle: sending FileHandle) {
        self.handle = Mutex(handle)
    }

    @Sendable func write(_ line: String) {
        // If nobody reads any more, there is nobody to tell either.
        handle.withLock { try? $0.write(contentsOf: Data((line + "\n").utf8)) }
    }
}

private enum Command {
    case help, version, status, models, mcp
    case transcribe(path: String, language: String?)

    struct UsageError: Error {
        let text: String
    }

    init(_ arguments: ArraySlice<String>) throws(UsageError) {
        guard let name = arguments.first else { throw UsageError(text: "no command given.") }
        let rest = arguments.dropFirst()
        switch name {
        case "--help", "-h", "help": self = .help
        case "--version": self = .version
        case "transcribe":
            self = try Self.transcription(rest)
            return
        case "status": self = .status
        case "models": self = .models
        case "mcp": self = .mcp
        default: throw UsageError(text: "unknown command.")
        }
        guard rest.isEmpty else { throw UsageError(text: "too many arguments.") }
    }

    private static func transcription(_ arguments: ArraySlice<String>) throws(UsageError) -> Command {
        var path: String?
        var language: String?
        var rest = arguments
        while let argument = rest.popFirst() {
            if argument == "--language" {
                guard let code = rest.popFirst() else { throw UsageError(text: "--language needs a code such as \"en\".") }
                language = code
            } else if argument.hasPrefix("--") {
                throw UsageError(text: "unknown option.")
            } else if path == nil {
                path = argument
            } else {
                throw UsageError(text: "only one file at a time.")
            }
        }
        guard let path else { throw UsageError(text: "no audio file given.") }
        return .transcribe(path: path, language: language)
    }
}
