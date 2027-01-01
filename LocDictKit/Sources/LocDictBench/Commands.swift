import Darwin
import Foundation
import LocDictAgent
import LocDictBenchKit
import LocDictCore
import LocDictEngines

// Prints figures only, never recognized text. Texts are found in the result file alone.

let usage = """
    Usage:
      locdict-bench transcribe --models <folder> --engine <engine> --list <file> --audio <folder>
                               [--language <code>|auto] [--limit <n>] [--padding <seconds>] [--split] --out <result.json>
      locdict-bench score <result.json>
      locdict-bench compare <A.json> <B.json>
      locdict-bench latency --models <folder> --engine <engine> --audio <file>
                            [--language <code>|auto] [--padding <seconds>] [--split] [--runs <n>]
      locdict-bench preview --models <folder> --engine <engine> --list <file> --audio <folder>
                            [--language <code>|auto] [--limit <n>] [--step <seconds>] [--maximum <seconds>]
                            [--split | --as-app] --out <result.json>
      locdict-bench preview-score <result.json>
      locdict-bench soak --models <folder> --engine <engine> --list <file> --audio <folder>
                         --long-list <file> --long-audio <folder> --silence <folder>
                         [--switch-to <engine>] [--language <code>|auto] [--runs <n>]
                         [--realtime [--preview]] --out <result.txt>
      locdict-bench verify --models <folder>

    Engines:   \(engineNames.joined(separator: ", "))
    --models   Folder with one subfolder per engine.
    --list     One recording per line: file name without extension, white space, spoken text.
               A name without text stands for silence or noise.
    --audio    transcribe: folder with <name>.wav or <name>.m4a; latency: one recording.
    --language Default: de.
    --padding  Silence added before and after every recording. Default: 0.
    --split    Recognize long recordings the way the app does: cut at pauses into sections.
    --runs     latency: recognitions after the first one, default 10. soak: dictations, default 500.
    --switch-to  soak: change to this model after a fifth of the dictations, and back a tenth later.
    --silence  soak: folder with recordings (.wav) without speech.
    --step     preview: whole seconds of new audio between two recognitions. Default: 1.
    --maximum  preview: use only this many whole seconds of every recording.
    --as-app   preview: measure the live preview of the app instead of recognizing everything
               again in every step.
    --realtime soak: play the recordings of sentences at the speed they were spoken, and release
               the key at their end, every second time half a second before it.
    --preview  soak: with the live preview; only together with --realtime.
    """

private let engineNames = ["cohere-nano", "cohere-large", "parakeet-ultra"]

/// A problem that is explained to the user in one sentence.
struct CommandError: Error {
    var message: String
    var isUsage = false

    static func usage(_ message: String) -> CommandError { CommandError(message: message, isUsage: true) }
}

/// Returns the exit code: 0 for success, 64 for a wrong command line, 1 for everything else.
func runCommandLine(_ arguments: [String]) async -> Int32 {
    let rest = Array(arguments.dropFirst())
    do {
        switch arguments.first {
        case "transcribe": try await transcribe(rest)
        case "score": try score(rest)
        case "compare": try compare(rest)
        case "latency": try await latency(rest)
        case "preview": try await preview(rest)
        case "preview-score": try previewScore(rest)
        case "soak": try await soak(rest)
        case "verify": try verify(rest)
        case "help", "--help", "-h": print(usage)
        case nil: throw CommandError.usage("no command given")
        case let command?: throw CommandError.usage("unknown command “\(command)”")
        }
        return 0
    } catch let error as CommandError {
        printError("locdict-bench: \(error.message)")
        if error.isUsage { printError("\n" + usage) }
        return error.isUsage ? 64 : 1
    } catch {
        printError("locdict-bench: \(error)")
        return 1
    }
}

// MARK: - Commands

private func transcribe(_ arguments: [String]) async throws {
    let options = try Options(
        arguments, allowed: ["models", "engine", "list", "audio", "language", "limit", "padding", "out"], flags: ["split"])
    let language = try options.language()
    let padding = try options.padding()
    let limit = try options.positiveInteger("limit")
    let output = try options.url("out")
    let audioFolder = try options.url("audio")

    // Everything that can be checked is checked before the long part starts.
    guard !fileExists(output) else {
        throw CommandError(message: "the result file exists already; remove it or choose another name")
    }
    guard FileManager.default.isWritableFile(atPath: output.deletingLastPathComponent().path(percentEncoded: false))
    else { throw CommandError(message: "the folder for the result file does not exist or is not writable") }

    var entries: [BenchList.Entry]
    do {
        entries = try BenchList.parse(String(contentsOf: options.url("list"), encoding: .utf8))
    } catch BenchListError.empty {
        throw CommandError(message: "the list is empty")
    } catch BenchListError.duplicateName(let name) {
        throw CommandError(message: "the list contains “\(name)” more than once")
    }
    if let limit { entries = Array(entries.prefix(limit)) }
    let items = try entries.map { entry in
        let candidates = ["wav", "m4a"].map { audioFolder.appending(path: "\(entry.name).\($0)") }
        guard let file = candidates.first(where: fileExists) else {
            throw CommandError(message: "no recording for “\(entry.name)” in the audio folder")
        }
        return BenchItem(name: entry.name, reference: entry.reference) { try readAudio(file) }
    }

    let (engine, manifest) = try prepareEngine(options)
    let report = try await BenchRunner(engine: engine, language: language, padding: padding)
        .run(items, modelRevision: manifest.revision) { finished in
            if finished.isMultiple(of: 25) || finished == items.count { printError("\(finished)/\(items.count)") }
        }
    try report.write(to: output)
    printScore(report)
}

private func score(_ arguments: [String]) throws {
    printScore(try readReport(files(arguments, count: 1)[0]))
}

private func compare(_ arguments: [String]) throws {
    let reports = try files(arguments, count: 2).map(readReport)
    let result: PairedComparison
    do {
        result = try PairedComparison(reports[0], reports[1])
    } catch ComparisonError.differentReferences(let name) {
        throw CommandError(message: "the two results have different reference texts for “\(name)”")
    } catch ComparisonError.tooFewSentences {
        throw CommandError(message: "the two results have fewer than two different sentences in common")
    }

    let names = reports.map { Set($0.pieces.map(\.name)) }
    let common = names[0].intersection(names[1]).count
    for (label, report) in zip(["A", "B"], reports) { print("\(label)  \(settings(of: report))") }
    print("Recordings in common  \(common) (only in A: \(names[0].count - common), only in B: \(names[1].count - common))")
    print("Different sentences   \(result.sentences)")
    print("Errors A              \(result.errorsA) of \(result.words) words = \(percent(result.rateA))")
    print("Errors B              \(result.errorsB) of \(result.words) words = \(percent(result.rateB))")
    print("A minus B             \(points(result.difference)) percentage points")
    print("95 % range            \(points(result.lowerBound)) to \(points(result.upperBound))")
    if result.excludesZero {
        print("Zero is outside the range: \(result.difference < 0 ? "A" : "B") makes fewer errors.")
    } else {
        print("Zero is inside the range: the difference may be chance.")
    }
    if result.words < 500 { print("Note: fewer than 500 words. Too little material for a decision.") }
}

private func latency(_ arguments: [String]) async throws {
    let options = try Options(arguments, allowed: ["models", "engine", "audio", "language", "padding", "runs"], flags: ["split"])
    let language = try options.language()
    let padding = try options.padding()
    let runs = try options.positiveInteger("runs") ?? 10
    let clip = try readAudio(options.url("audio"))
    let (engine, _) = try prepareEngine(options)

    let memoryBefore = memoryFootprint()
    let result = try await BenchRunner(engine: engine, language: language, padding: padding)
        .measureLatency(of: clip, warmRuns: runs)
    let memoryAfter = memoryFootprint()

    print("Engine                \(engine.id)")
    print("Audio                 \(seconds(result.audioSeconds))")
    print("Load                  \(seconds(result.loadSeconds))")
    print("First recognition     \(seconds(result.firstSeconds))")
    print("Median of next \(runs)".padding(toLength: 22, withPad: " ", startingAt: 0)
        + (result.medianWarmSeconds.map(seconds) ?? "-"))
    // Memory the system uses on behalf of the process, for example for the Neural Engine, may be missing here.
    print("Memory                \(memory(memoryAfter?.current)) (before loading: \(memory(memoryBefore?.current)), peak: \(memory(memoryAfter?.peak)))")
}

/// Recognizes growing beginnings of every recording, as a live preview would.
private func preview(_ arguments: [String]) async throws {
    let options = try Options(
        arguments, allowed: ["models", "engine", "list", "audio", "language", "limit", "step", "maximum", "out"],
        flags: ["split", "as-app"])
    let asApp = options.has("as-app")
    guard !(asApp && options.has("split")) else {
        throw CommandError.usage("--as-app divides long recordings by itself; leave out --split")
    }
    let language = try options.language()
    let step = try options.positiveInteger("step") ?? 1
    let maximum = try options.positiveInteger("maximum")
    let limit = try options.positiveInteger("limit")
    let output = try options.url("out")
    let audioFolder = try options.url("audio")
    guard !fileExists(output) else {
        throw CommandError(message: "the result file exists already; remove it or choose another name")
    }
    guard FileManager.default.isWritableFile(atPath: output.deletingLastPathComponent().path(percentEncoded: false))
    else { throw CommandError(message: "the folder for the result file does not exist or is not writable") }

    let entries = try BenchList.parse(String(contentsOf: options.url("list"), encoding: .utf8))
    let items = entries.prefix(limit ?? entries.count).map { entry in
        BenchItem(name: entry.name, reference: entry.reference) {
            try readAudio(audioFolder.appending(path: "\(entry.name).wav"))
        }
    }
    let (engine, manifest) = try prepareEngine(options)
    let maximumSeconds = maximum.map(Double.init)
    let progress = { (finished: Int) in
        if finished.isMultiple(of: 25) || finished == items.count { printError("\(finished)/\(items.count)") }
    }
    let report = if asApp {
        try await AppPreviewRunner(
            engine: engine, profile: profile(for: engine.id), language: language, step: Double(step),
            maximumSeconds: maximumSeconds
        ).run(items, modelRevision: manifest.revision, progress: progress)
    } else {
        try await PreviewRunner(
            engine: engine, language: language, step: Double(step), maximumSeconds: maximumSeconds
        ).run(items, modelRevision: manifest.revision, progress: progress)
    }
    try report.write(to: output)
    printPreviewScore(PreviewScore(report))
}

private func previewScore(_ arguments: [String]) throws {
    let file = try files(arguments, count: 1)[0]
    guard let report = try? PreviewReport(contentsOf: file) else {
        // The error itself could quote the contents of the file.
        throw CommandError(message: "“\(file.lastPathComponent)” cannot be read as a preview result")
    }
    printPreviewScore(PreviewScore(report))
}

/// Endurance test: many dictations through the whole workflow of the app, without microphone and
/// without inserting anything.
private func soak(_ arguments: [String]) async throws {
    let options = try Options(
        arguments,
        allowed: [
            "models", "engine", "list", "audio", "long-list", "long-audio", "silence", "switch-to", "language", "runs", "out",
        ], flags: ["realtime", "preview"])
    guard options.has("realtime") || !options.has("preview") else {
        throw CommandError.usage("--preview needs --realtime: without it there is no time to show anything")
    }
    let language = try options.language()
    let runs = try options.positiveInteger("runs") ?? 500
    let output = try options.url("out")
    guard !fileExists(output) else {
        throw CommandError(message: "the result file exists already; remove it or choose another name")
    }
    guard FileManager.default.isWritableFile(atPath: output.deletingLastPathComponent().path(percentEncoded: false))
    else { throw CommandError(message: "the folder for the result file does not exist or is not writable") }

    func recordings(_ list: String, _ audio: String) throws -> [BenchItem] {
        let folder = try options.url(audio)
        return try BenchList.parse(String(contentsOf: options.url(list), encoding: .utf8)).map { entry in
            let file = folder.appending(path: "\(entry.name).wav")
            guard fileExists(file) else { throw CommandError(message: "no recording for “\(entry.name)”") }
            return BenchItem(name: entry.name, reference: entry.reference) { try readAudio(file) }
        }
    }
    let silence = try FileManager.default
        .contentsOfDirectory(at: options.url("silence"), includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "wav" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        .map { file in BenchItem(name: file.lastPathComponent, reference: "") { try readAudio(file) } }
    guard !silence.isEmpty else { throw CommandError(message: "no recordings without speech") }
    let material = SoakMaterial(
        sentences: try recordings("list", "audio"), long: try recordings("long-list", "long-audio"), silence: silence)

    let store = ModelStore(root: try options.url("models"))
    let names = [try options.required("engine")] + (options.value("switch-to").map { [$0] } ?? [])
    for name in names {
        guard engineNames.contains(name) else { throw CommandError.usage("unknown engine “\(name)”") }
        guard store.state(of: try manifest(for: name)) == .installed else {
            throw CommandError(message: "the model “\(name)” is missing or incomplete in the models folder")
        }
    }
    let first = EngineID(rawValue: names[0])
    var switches: [Int: EngineID] = [:]
    if names.count > 1, runs >= 10 {
        switches = [runs / 5 + 1: EngineID(rawValue: names[1]), runs * 3 / 10 + 1: first]
    }

    // Assembled as in the app. Apple's recognition is left out: it depends on this Mac's settings.
    let selection = Selection(first)
    let registry = EngineRegistry(
        machine: .current(), selection: { await selection.engine },
        make: { id in id == .apple ? nil : try? Engines.make(id, store: store) })
    let runner = SoakRunner(
        engines: registry, language: language,
        vocabulary: Vocabulary(parsing: "zebra fink => Zebrafink\nund => und\nmega watt => Megawatt"),
        pace: options.has("realtime") ? .realtime(preview: options.has("preview")) : .atOnce,
        memory: { memoryFootprint()?.current },
        select: { await selection.change(to: $0) },
        prepare: { id in
            await registry.unloadAll(except: id)
            try? await registry.engine(id)?.load()
        })
    let report = try await runner.run(runs, material: material, startingWith: first, switches: switches) { done in
        if done.isMultiple(of: 25) || done == runs { printError("\(done)/\(runs)") }
    }
    let text = report.text + "\nPeak memory of the process          \(memory(memoryFootprint()?.peak))\n"
    try Data(text.utf8).write(to: output, options: .atomic)
    print(text, terminator: "")
    guard report.passed else { throw CommandError(message: "the endurance test found problems") }
}

/// The model selected in the settings.
private actor Selection {
    private(set) var engine: EngineID
    init(_ engine: EngineID) { self.engine = engine }
    func change(to engine: EngineID) { self.engine = engine }
}

private func verify(_ arguments: [String]) throws {
    let options = try Options(arguments, allowed: ["models"])
    let store = ModelStore(root: try options.url("models"))
    var installed = 0
    var damaged = 0
    for name in engineNames {
        let manifest = try manifest(for: name)
        let label = name.padding(toLength: 16, withPad: " ", startingAt: 0)
        guard store.state(of: manifest) != .notInstalled else {
            print("\(label)not installed")
            continue
        }
        installed += 1
        do {
            try store.verify(store.folder(for: manifest), against: manifest)
            print("\(label)intact (\(manifest.files.count) files, \(manifest.totalBytes / 1_000_000) MB)")
        } catch ModelStoreError.incomplete(let file) {
            damaged += 1
            print("\(label)DAMAGED: missing or wrong size: \(file)")
        } catch ModelStoreError.checksumMismatch(let file) {
            damaged += 1
            print("\(label)DAMAGED: wrong contents: \(file)")
        }
    }
    if installed == 0 { throw CommandError(message: "the folder contains none of the models") }
    if damaged > 0 { throw CommandError(message: "damaged models: \(damaged)") }
}

// MARK: - Helpers

private func prepareEngine(_ options: Options) throws -> (any SpeechEngine, ModelManifest) {
    let name = try options.required("engine")
    guard engineNames.contains(name) else {
        throw CommandError.usage("unknown engine “\(name)”")
    }
    let manifest = try manifest(for: name)
    let store = ModelStore(root: try options.url("models"))
    // A model with missing files can crash the process while loading.
    guard store.state(of: manifest) == .installed else {
        throw CommandError(message: "the model “\(name)” is missing or incomplete in the models folder")
    }
    guard let engine = makeEngine(id: manifest.engine, store: store, split: options.has("split")) else {
        throw CommandError(message: "the engine “\(name)” is not connected to this tool yet")
    }
    #if DEBUG
        printError("Note: this is a debug build. Build with “-c release” before relying on the times.")
    #endif
    return (engine, manifest)
}

private func manifest(for name: String) throws -> ModelManifest {
    guard let manifest = try ModelManifest.bundled(for: EngineID(rawValue: name)) else {
        throw CommandError(message: "there is no file list for “\(name)”")
    }
    return manifest
}

private func readAudio(_ file: URL) throws -> AudioClip {
    do {
        let reader = try DescriptorAudioReader(
            descriptor: OwnedDescriptor.openForReading(path: file.path(percentEncoded: false)))
        var clip = AudioClip()
        while let part = try reader.next(maximumSamples: 1 << 20) { clip.samples += part.samples }
        return clip
    } catch {
        throw CommandError(message: "cannot read the recording “\(file.lastPathComponent)”: \(error)")
    }
}

private func readReport(_ file: URL) throws -> BenchReport {
    do {
        return try BenchReport(contentsOf: file)
    } catch {
        // The error itself could quote the contents of the file.
        throw CommandError(message: "“\(file.lastPathComponent)” cannot be read as a result file")
    }
}

private func files(_ arguments: [String], count: Int) throws -> [URL] {
    guard arguments.count == count, !arguments.contains(where: { $0.hasPrefix("--") }) else {
        throw CommandError.usage("expected \(count) result file\(count == 1 ? "" : "s")")
    }
    return arguments.map { URL(filePath: $0) }
}

private func fileExists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
}

/// The memory macOS charges to this process ("Memory" in Activity Monitor), in bytes.
private func memoryFootprint() -> (current: UInt64, peak: UInt64)? {
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return status == 0 ? (usage.ri_phys_footprint, usage.ri_lifetime_max_phys_footprint) : nil
}

/// Reads `--name value` pairs and `--name` switches.
private struct Options {
    private var values: [String: String] = [:]
    private var switches: Set<String> = []

    func has(_ flag: String) -> Bool { switches.contains(flag) }

    init(_ arguments: [String], allowed: Set<String>, flags: Set<String> = []) throws {
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            let name = String(argument.dropFirst(2))
            if argument.hasPrefix("--"), flags.contains(name) {
                switches.insert(name)
                continue
            }
            guard argument.hasPrefix("--"), allowed.contains(name) else {
                throw CommandError.usage("unexpected argument “\(argument)”")
            }
            guard let value = rest.popFirst(), !value.hasPrefix("--") else {
                throw CommandError.usage("--\(name) needs a value")
            }
            guard values.updateValue(value, forKey: name) == nil else {
                throw CommandError.usage("--\(name) was given twice")
            }
        }
    }

    func required(_ name: String) throws -> String {
        guard let value = values[name] else { throw CommandError.usage("--\(name) is missing") }
        return value
    }

    func value(_ name: String) -> String? { values[name] }

    func url(_ name: String) throws -> URL { URL(filePath: try required(name)) }

    func positiveInteger(_ name: String) throws -> Int? {
        guard let text = values[name] else { return nil }
        guard let number = Int(text), number > 0 else {
            throw CommandError.usage("--\(name) needs a whole number above 0")
        }
        return number
    }

    func padding() throws -> TimeInterval {
        guard let text = values["padding"] else { return 0 }
        guard let seconds = Double(text), (0...60).contains(seconds) else {
            throw CommandError.usage("--padding needs seconds from 0 to 60, with a point: 0.3")
        }
        return seconds
    }

    func language() throws -> LanguageChoice {
        let code = values["language"] ?? "de"
        if code == "auto" { return .automatic }
        guard code.count == 2, code.allSatisfy({ $0.isASCII && $0.isLowercase }) else {
            throw CommandError.usage("--language needs a two-letter code or “auto”")
        }
        return .fixed(SpeechLanguage(rawValue: code))
    }
}

// MARK: - Output

private func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func printScore(_ report: BenchReport) {
    let score = BenchScore(report)
    print("Run                   \(settings(of: report))")
    print("Recordings            \(score.pieces)")
    print("Words                 \(score.words)")
    print("Errors                \(score.errors) (substituted \(score.substitutions), missing \(score.deletions), added \(score.insertions))")
    print("Error rate            \(score.rate.map(percent) ?? "-")")
    print("Empty texts           \(score.emptyTexts)")
    print("First word lost       \(score.lostFirstWords) (including empty texts)")
    print("Last word lost        \(score.lostLastWords) (including empty texts)")
    print("Without speech        \(score.silentPieces), of these with text: \(score.silentPiecesWithText)")
    print("Engine errors         \(score.failures)")
    print("Load                  \(seconds(report.loadSeconds))")
    print("Median recognition    \(score.medianRecognitionSeconds.map(seconds) ?? "-")")
}

private func printPreviewScore(_ score: PreviewScore) {
    func share(_ part: Int, _ whole: Int) -> String {
        "\(part) of \(whole)" + (whole == 0 ? "" : " = " + percent(Double(part) / Double(whole)))
    }
    print("Engine                \(score.report.engine), a refresh every \(score.report.step) s")
    print("Recordings            \(score.report.pieces.count)")
    print("Refreshes             \(score.states.count), of these without text: \(score.emptyStates)")
    print("Engine errors         \(score.failures)")
    printAppPreviewFigures(score.report)
    for hidden in 0...3 {
        let pieces = score.agreements(hiddenWords: hidden)
        let all = pieces.reduce(PreviewAgreement(), +)
        let shares = pieces.compactMap(\.stability)
        print(hidden == 0 ? "-- All words" : "-- Without the last \(hidden) word(s)")
        print("Stable words          \(share(all.stableWords, all.shownWords))")
        print("Same word number      \(share(all.samePositionWords, all.shownWords))")
        print("Changed later         \(share(all.changedWords, all.distinctWords))")
        print("Recordings by share of stable words (\(shares.count) with text):")
        let limits = [1.0, 0.95, 0.9, 0.8, 0.7, 0.5]
        print("  " + limits.map { limit in "≥\(Int(limit * 100)) %: \(shares.count { $0 >= limit })" }.joined(separator: " · "))
        print("  median \(Statistics.median(shares).map(percent) ?? "-"), lowest \(shares.min().map(percent) ?? "-")")
        let changes = pieces.count { $0.changedWords == 0 && $0.distinctWords > 0 }
        print("  recordings without any change: \(changes)")
    }
    print("-- By length of audio: refreshes · stable words, all / without the last word · median and longest time")
    let lengths = Set(score.states.map { Int($0.audioSeconds.rounded()) }).sorted()
    for length in lengths where length <= 6 || [8, 10, 15, 16, 20, 30, 40, 50, 58].contains(length) {
        let times = score.recognitionSeconds(atSeconds: Double(length))
        let all = score.agreement(atSeconds: Double(length))
        let held = score.agreement(atSeconds: Double(length), hiddenWords: 1)
        print(
            "\(length) s".padding(toLength: 6, withPad: " ", startingAt: 0)
                + "\(times.count) · \(share(all.stableWords, all.shownWords)) / \(share(held.stableWords, held.shownWords))"
                + " · \(Statistics.median(times).map(seconds) ?? "-"), \(times.max().map(seconds) ?? "-")")
    }
    print("Computing time        \(score.load.map(percent) ?? "-") of the length of the recordings (refreshes only)")
}

/// One line per recording, named by its place in the list.
private func printAppPreviewFigures(_ report: PreviewReport) {
    guard report.pieces.contains(where: { $0.states.contains { $0.askedEngine != nil } }) else { return }
    let figures = report.pieces.map(AppPreviewFigures.init)
    print("-- Preview of the app, by recording: steps · model asked · at rest · median and longest time when asked"
        + " · words in the last step, in the final text")
    for case (let index, let figures?) in figures.enumerated() {
        print(
            "\(index + 1)".padding(toLength: 6, withPad: " ", startingAt: 0)
                + "\(figures.steps) · \(figures.asked) · \(figures.atRest)"
                + " · \(figures.medianSeconds.map(seconds) ?? "-"), \(figures.longestSeconds.map(seconds) ?? "-")"
                + " · \(figures.lastWords), \(figures.finalWords)")
    }
}

private func settings(of report: BenchReport) -> String {
    "\(report.engine), language \(report.language), padding \(report.padding) s"
}

private func percent(_ share: Double) -> String { String(format: "%.2f %%", share * 100) }
private func points(_ share: Double) -> String { String(format: "%+.2f", share * 100) }
private func seconds(_ value: Double) -> String { String(format: "%.3f s", value) }
private func memory(_ bytes: UInt64?) -> String { bytes.map { "\($0 / 1_000_000) MB" } ?? "unknown" }
