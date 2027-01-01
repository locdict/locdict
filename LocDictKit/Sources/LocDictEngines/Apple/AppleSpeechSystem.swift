import AVFoundation
import Foundation
import LocDictCore
import Speech

/// Everything the engine asks of macOS. Tests put a stand-in here.
protocol AppleSpeechSystem: Sendable {
    /// The user's languages as set in macOS, most important first ("de-DE", "en-GB").
    var preferredLanguages: [String] { get }
    /// Apple's recognizers in order of preference.
    func inventory() async -> [AppleTranscriberInventory]
    /// Loads the models into memory.
    func prepare(_ choice: AppleRecognizerChoice) async throws
    /// Returns the final text. Stops early when the task is cancelled.
    func recognize(_ clip: AudioClip, with choice: AppleRecognizerChoice, hints: [String]) async throws -> String
    func releaseModels() async
    /// Downloads the language pack.
    func install(_ choice: AppleRecognizerChoice, onProgress: @escaping @Sendable (Double) -> Void) async throws
}

/// The real thing: `SpeechAnalyzer` and its modules.
///
/// Nothing here asks for the "Speech Recognition" permission. According to Apple only the older
/// `SFSpeechRecognizer`, which may send audio to a server, needs it.
struct MacSpeechSystem: AppleSpeechSystem {
    /// Models stay in memory until `releaseModels()`, so that every dictation starts at once.
    private static let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)

    // Not `Locale.current`: that one follows the languages the app is translated into.
    var preferredLanguages: [String] { Locale.preferredLanguages }

    func inventory() async -> [AppleTranscriberInventory] {
        var result: [AppleTranscriberInventory] = []
        if SpeechTranscriber.isAvailable {
            result.append(AppleTranscriberInventory(
                transcriber: .speech,
                supported: await SpeechTranscriber.supportedLocales,
                installed: await SpeechTranscriber.installedLocales))
        }
        result.append(AppleTranscriberInventory(
            transcriber: .dictation,
            supported: await DictationTranscriber.supportedLocales,
            installed: await DictationTranscriber.installedLocales))
        return result
    }

    func prepare(_ choice: AppleRecognizerChoice) async throws {
        await Self.reserve(choice.locale)
        let module = Self.module(for: choice)
        let analyzer = SpeechAnalyzer(modules: [module], options: Self.options)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
        do {
            try await analyzer.prepareToAnalyze(in: format)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        await analyzer.cancelAndFinishNow()
    }

    func recognize(_ clip: AudioClip, with choice: AppleRecognizerChoice, hints: [String]) async throws -> String {
        await Self.reserve(choice.locale)
        switch choice.transcriber {
        case .speech:
            // Hints are left out: Apple documents them for the other recognizer only.
            return try await Self.run(Self.speechTranscriber(choice.locale), on: clip, hints: []) { $0.text }
        case .dictation:
            return try await Self.run(Self.dictationTranscriber(choice.locale), on: clip, hints: hints) { $0.text }
        }
    }

    func releaseModels() async {
        await SpeechModels.endRetention()
    }

    func install(_ choice: AppleRecognizerChoice, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        // `nil`: everything is there already.
        guard let request = try await AssetInventory.assetInstallationRequest(
            supporting: [Self.module(for: choice)]) else { return }
        let observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
            onProgress(min(max(progress.fractionCompleted, 0), 1))
        }
        defer { observation.invalidate() }
        try await request.downloadAndInstall()
    }

    // MARK: - Modules

    // No reporting options: only final results, no interim text.

    private static func speechTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
    }

    private static func dictationTranscriber(_ locale: Locale) -> DictationTranscriber {
        DictationTranscriber(
            locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
            reportingOptions: [], attributeOptions: [])
    }

    private static func module(for choice: AppleRecognizerChoice) -> any SpeechModule {
        switch choice.transcriber {
        case .speech: speechTranscriber(choice.locale)
        case .dictation: dictationTranscriber(choice.locale)
        }
    }

    /// Tells macOS that this app uses the language pack, which may have been installed by another
    /// app. A failure is not fatal here: if it matters, the recognition itself reports it.
    private static func reserve(_ locale: Locale) async {
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    // MARK: - Recognition

    private static func run<Module: SpeechModule>(
        _ module: Module, on clip: AudioClip, hints: [String],
        text: @escaping @Sendable (Module.Result) -> AttributedString
    ) async throws -> String {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw EngineError.recognitionFailed(reason: "no audio format")
        }
        let input = AnalyzerInput(buffer: try AppleAudio.convert(AppleAudio.buffer(from: clip), to: format))
        let analyzer = SpeechAnalyzer(modules: [module], options: options)

        return try await withTaskCancellationHandler {
            if !hints.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = hints
                try await analyzer.setContext(context)
            }
            // Results are collected while the analysis is running.
            async let recognized = collect(module, text: text)
            let (inputs, feed) = AsyncStream<AnalyzerInput>.makeStream()
            feed.yield(input)
            feed.finish()
            do {
                try await analyzer.start(inputSequence: inputs)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                // Ends the stream of results, which would otherwise be waited for forever.
                await analyzer.cancelAndFinishNow()
                throw error
            }
            return try await recognized
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func collect<Module: SpeechModule>(
        _ module: Module, text: @Sendable (Module.Result) -> AttributedString
    ) async throws -> String {
        var whole = ""
        for try await result in module.results where result.isFinal {
            whole += String(text(result).characters)
        }
        return whole
    }
}

/// Brings audio into the form Apple's recognizer asks for.
enum AppleAudio {
    static let conversionFailed = EngineError.recognitionFailed(reason: "audio conversion")

    static func buffer(from clip: AudioClip) throws -> AVAudioPCMBuffer {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: AudioClip.sampleRate, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clip.samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { throw conversionFailed }
        clip.samples.withUnsafeBufferPointer { samples in
            if let start = samples.baseAddress { channel.update(from: start, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(clip.samples.count)
        return buffer
    }

    /// Converts a complete recording in one go.
    static func convert(_ source: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if source.format == format { return source }
        let frames = Double(source.frameLength) * format.sampleRate / source.format.sampleRate
        guard
            let converter = AVAudioConverter(from: source.format, to: format),
            let target = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames.rounded(.up)) + 1_024)
        else { throw conversionFailed }

        // The converter calls the block on this thread, before `convert` returns.
        nonisolated(unsafe) var input: AVAudioPCMBuffer? = source
        var failure: NSError?
        let status = converter.convert(to: target, error: &failure) { _, inputStatus in
            // The recording once, then the end.
            defer { input = nil }
            inputStatus.pointee = input == nil ? .endOfStream : .haveData
            return input
        }
        guard status != .error, failure == nil else { throw conversionFailed }
        return target
    }
}
