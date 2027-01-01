import AppKit
import LocDictAgent
import LocDictAudio
import LocDictCore
import LocDictDesktop
import LocDictEngines
import ServiceManagement
import Synchronization

/// Creates the parts of the app and connects them. There is no workflow logic in here: the
/// workflow lives in `DictationCoordinator`, and each part is tested in its own module.
@MainActor
final class AppServices {
    let model: AppModel

    private let paths: AppPaths
    private let settingsStore: FileSettingsStore
    private let log: any EventLog
    /// Returns when the logs are written. Does nothing in the released app, which keeps none.
    private let flushLogs: @Sendable () -> Void
    private let modelStore: ModelStore
    private let downloader: ModelDownloader
    private let registry: EngineRegistry
    private let coordinator: DictationCoordinator
    private let trigger: TriggerMonitor
    private let agent: AgentService
    private let delivery: DesktopTextDelivery
    private let sounds: SoundPlayer
    private let muter: OutputMuter
    private let vocabulary: FileVocabularySource
    /// For questions to the audio system, which may never answer. Not a task: Swift has only a few
    /// threads for all tasks together.
    private let audioQuestions = DispatchQueue(label: "LocDict.audio-questions", qos: .userInitiated)

    private var triggerLoop: Task<Void, Never>?
    private var downloads: [EngineID: Task<Void, Never>] = [:]
    private var applied: AppSettings
    /// Writes the settings and the accesses, always as they are at that moment. Waits for nothing
    /// but the disk.
    private lazy var saveWorker = CoalescingWorker { [unowned self] in await save() }
    /// Lets the parts of the app know the settings that were stored.
    private lazy var applyWorker = CoalescingWorker { [unowned self] in await applySettings() }
    /// Makes the selected model ready, one step at a time.
    private lazy var prepareWorker = CoalescingWorker { [unowned self] in await prepareSelectedModel() }
    /// Set when the preparation ran while a dictation or a job for a program was under way. That
    /// work may load a model again that was just let go; when it has ended, the preparation runs
    /// once more.
    private var preparesAgainWhenIdle = false
    private var workspaceObservers: [any NSObjectProtocol] = []
    /// Models whose download failed since the app started. They are not tried again unasked.
    private var failedDownloads: Set<EngineID> = []
    /// Models that are being removed. Until that is over, they are neither removed again nor
    /// downloaded.
    private var removals: Set<EngineID> = []
    /// What the list of models was last made for.
    private var modelsShownFor: (engine: EngineID?, language: LanguageChoice)?
    /// Switches the interface for agents. On its own, so that it waits for nothing else and
    /// nothing else waits for it.
    private lazy var agentWorker = CoalescingWorker { [unowned self] in await reconcileAgentInterface() }

    init() {
        // A build with the identity of the development build has its own defaults, so that it
        // never shares a dictation key with an installed app unasked. That follows the identity,
        // not the logs: such a build can be made without them.
        let flavor = AppPaths.isDevelopmentIdentity ? BuildFlavor.development : .release
        let systemLanguage = Locale.preferredLanguages.first
            .map { SpeechLanguage(rawValue: String($0.prefix(2))) }
        let paths = AppPaths()
        let settingsStore = FileSettingsStore(file: paths.settings, flavor: flavor, systemLanguage: systemLanguage)
        let vocabulary = FileVocabularySource(file: paths.vocabulary)
        #if DEBUG || DEVLOG
        // Development builds keep a log of events (figures only) and the text after every step of
        // a dictation, to see whether a correction improved it.
        let log = FileEventLog(file: paths.log)
        let texts = DevelopmentLog(file: paths.texts)
        let trace: (any TextTrace)? = texts
        flushLogs = {
            log.flush()
            texts.flush()
        }
        #else
        // The released app keeps no log, neither figures nor text.
        let log = NoLog()
        let trace: (any TextTrace)? = nil
        flushLogs = {}
        #endif
        let modelStore = ModelStore(root: paths.models)
        let activity = DictationActivity()

        let defaults = AppSettings.defaults(for: flavor, systemLanguage: systemLanguage)
        let model = AppModel(
            settings: defaults,
            permissions: PermissionStatus.current(),
            setupFinished: FileManager.default.fileExists(atPath: paths.setupFinished.path(percentEncoded: false)))
        let muter = OutputMuter(file: paths.mutedOutput)
        self.muter = muter
        let sounds = SoundPlayer(muter: muter, settings: { [model] in model.settings })
        self.sounds = sounds
        self.vocabulary = vocabulary
        let feedback = FeedbackBridge(model: model, activity: activity, log: log, sounds: sounds)

        // Without an explicit choice, Apple's recognition is used: it needs no download.
        let registry = EngineRegistry(
            machine: .current(),
            selection: { await settingsStore.load().engine ?? .apple },
            make: { id in try? Engines.make(id, store: modelStore) })

        // Only the choice is handed over. Which device it means, the recording finds out itself,
        // where a hanging audio system does no harm.
        let capture = MicrophoneCapture(microphone: { await settingsStore.load().microphone })
        delivery = DesktopTextDelivery()

        coordinator = DictationCoordinator(
            capture: capture,
            engines: registry,
            settings: settingsStore,
            vocabulary: vocabulary,
            processor: StandardTextProcessor(vocabulary: vocabulary),
            delivery: delivery,
            feedback: feedback,
            log: log,
            trace: trace,
            preview: PreviewBridge(model: model))

        let host = AgentHostAdapter(
            engine: { _ in await registry.selected() },
            language: { await settingsStore.load().language },
            models: {
                let language = await settingsStore.load().language
                return await registry.overview(for: language).map { row in
                    AgentModel(
                        id: row.descriptor.id.rawValue, name: row.descriptor.name,
                        installed: row.readiness.canStartDictation, selected: row.isSelected)
                }
            },
            activity: activity)
        agent = AgentService(
            directory: paths.agent, store: FileAccessStore(file: paths.accesses), host: host, observer: feedback)

        trigger = TriggerMonitor(triggers: defaults.triggerKeys, log: log)
        downloader = ModelDownloader(store: modelStore, fetcher: URLSessionFileFetcher())

        self.model = model
        self.paths = paths
        self.settingsStore = settingsStore
        self.log = log
        self.modelStore = modelStore
        self.registry = registry
        self.applied = defaults
    }

    /// Reads what is stored and starts the parts. Called once, when the app has launched.
    func start() async {
        // If the app ended while the speakers were muted for a dictation, they come back now.
        await muter.restoreAfterCrash()
        let settings = await settingsStore.load()
        applied = settings
        model.load(settings)
        model.actions = makeActions()
        await refreshAccesses()
        model.startsAtLogin = SMAppService.mainApp.status == .enabled
        watchForPreviousApp()
        log.record(LogEvent("app.started"))

        await coordinator.refresh()
        await refreshModels()
        modelsShownFor = (engine: settings.engine, language: settings.language)
        refreshMicrophones()
        trigger.setTriggers(settings.triggerKeys)
        // Before the setup is finished, nothing listens for keys.
        if model.setupFinished { startTrigger() }
        agentWorker.request()
        prepareWorker.request()
        watchWork()
    }

    /// Ends what must not be left open. Called when the app quits.
    func stop() async {
        trigger.stop()
        triggerLoop?.cancel()
        // The Mac must never stay silent because of this app.
        await sounds.restoreSpeakers()
        // First what must not be lost, and what waits for nothing but the disk: a switch or a
        // removed access that could not be written before gets its last chance here. The stores
        // are asked themselves, not what the windows show of them. Starting and quitting alone
        // never rewrites a file.
        let settingsAreBehind = await settingsStore.hasUnsavedChanges
        if saveWorker.isBusy || settingsAreBehind {
            await settingsStore.save(applied)
        }
        // Does nothing when no change of the accesses is waiting.
        await agent.saveAccesses()
        // A dictation whose words are recorded puts its text in place first.
        while hasTextUnderWay {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await agent.stop()
        log.record(LogEvent("app.stopped"))
        flushLogs()
    }

    /// `true` while a dictation is past its recording and its text is not yet in place.
    var hasTextUnderWay: Bool {
        switch model.phase {
        case .finishing, .recognizing, .loadingEngine, .processing, .inserting: true
        case .idle, .opening, .recording: false
        }
    }

    // MARK: - Dictation key

    private func startTrigger() {
        // Tried again with every call: the system may have refused before a permission was given.
        defer {
            if !trigger.start() { log.record(LogEvent("trigger.start-failed")) }
        }
        guard triggerLoop == nil else { return }
        // One loop, so "pressed" and "released" reach the workflow in their order.
        triggerLoop = Task { [coordinator, trigger, log] in
            for await signal in trigger.signals {
                switch signal {
                case .pressed:
                    await coordinator.triggerDown()
                case .released:
                    await coordinator.triggerUp()
                case .interrupted(let restored):
                    await coordinator.triggerUp()
                    log.record(LogEvent("trigger.interrupted", LogField("restored", .flag(restored))))
                }
            }
        }
    }

    // MARK: - Settings

    private func settingsChanged(_ new: AppSettings) {
        applied = new
        trigger.setTriggers(new.triggerKeys)
        agentWorker.request()
        saveWorker.request()
    }

    /// One run of `saveWorker`. Runs one at a time; a change that arrives meanwhile leads to one
    /// more run. So an older state can never be written over a newer one.
    private func save() async {
        await writeToDisk()
        applyWorker.request()
    }

    private func writeToDisk() async {
        await settingsStore.save(applied)
        model.settingsUnsaved = await settingsStore.hasUnsavedChanges
        await agent.saveAccesses()
        await refreshAccesses()
    }

    private func applySettings() async {
        await coordinator.refresh()
        // The models are asked only when their answer can have changed, not for every switch.
        let now = (engine: applied.engine, language: applied.language)
        guard modelsShownFor?.engine != now.engine || modelsShownFor?.language != now.language else { return }
        // Apple's language pack is one per language: a failure for one says nothing about another.
        if modelsShownFor?.language != now.language {
            failedDownloads.remove(.apple)
            model.downloadFailures[.apple] = nil
        }
        modelsShownFor = now
        await refreshModels()
        prepareWorker.request()
    }

    /// Brings the interface for agents to what the settings say now. Runs one at a time; switching
    /// on and off quickly cannot leave it on.
    private func reconcileAgentInterface() async {
        // One step per run. A change that arrives meanwhile leads to the next run.
        if await agent.isRunning != applied.agentInterfaceEnabled {
            guard applied.agentInterfaceEnabled else {
                await agent.stop()
                return
            }
            do {
                try await agent.start()
            } catch {
                log.record(LogEvent("agent.start-failed"))
                // The switch shows what is true, and "off" is what gets stored.
                model.change { $0.agentInterfaceEnabled = false }
            }
        }
    }

    private func refreshAccesses() async {
        model.accesses = await agent.accesses()
        model.accessesUnsaved = await agent.hasUnsavedAccesses()
    }

    // MARK: - Models

    private func refreshModels() async {
        let rows = await registry.overview(for: applied.language)
        let running = Set(downloads.keys)
        model.models = rows.map { row in
            let state: ModelRow.State = switch row.readiness {
            case .ready, .installed, .languageUnsupported: .installed
            case .notInstalled: .notInstalled
            case .unavailable(.modelDamaged): .damaged
            case .unavailable(let reason): .unavailable(reason)
            }
            // A download and a removal show their own state until they are over.
            let busy = running.contains(row.descriptor.id) || removals.contains(row.descriptor.id)
            let shown = busy ? currentState(of: row.descriptor.id) ?? state : state
            return ModelRow(
                descriptor: row.descriptor, state: shown,
                isRecommended: row.descriptor.id == ModelCatalog.standard.recommended)
        }
    }

    private func currentState(of id: EngineID) -> ModelRow.State? {
        model.models.first { $0.id == id }?.state
    }

    private func show(_ state: ModelRow.State, for id: EngineID) {
        guard let index = model.models.firstIndex(where: { $0.id == id }) else { return }
        model.models[index].state = state
    }

    private func install(_ id: EngineID) {
        guard downloads[id] == nil, !removals.contains(id), let fetch = fetch(for: id) else { return }
        failedDownloads.remove(id)
        model.downloadFailures[id] = nil
        show(.downloading(fraction: 0), for: id)
        showPreparation(.downloading(id, fraction: 0), ifSelected: id)
        let lastPercent = Mutex(-1)
        // Apple's language pack belongs to the language that is set now.
        let language = applied.language
        downloads[id] = Task { [log] in
            var installed = false
            do {
                try await fetch { fraction in
                    // At most one update per percent.
                    let percent = Int(fraction * 100)
                    guard lastPercent.withLock({ last in last == percent ? false : { last = percent; return true }() })
                    else { return }
                    Task { @MainActor in
                        // A late update must not overwrite the state after the download.
                        guard self.downloads[id] != nil else { return }
                        self.show(percent >= 100 ? .verifying : .downloading(fraction: fraction), for: id)
                        self.showPreparation(.downloading(id, fraction: min(fraction, 1)), ifSelected: id)
                    }
                }
                installed = true
                log.record(LogEvent("model.installed", LogField("model", .engine(id))))
            } catch {
                log.record(LogEvent("model.install-failed", LogField("model", .engine(id))))
                // Stopped by the user, or for a language that is no longer set: nothing to report.
                if !Task.isCancelled, !(error is CancellationError), id != .apple || self.applied.language == language {
                    if case ModelStoreError.notEnoughSpace = error {
                        self.model.downloadFailures[id] = .notEnoughSpace
                    } else {
                        self.model.downloadFailures[id] = .other
                    }
                }
            }
            self.downloads[id] = nil
            if !installed, id != .apple || self.applied.language == language { self.failedDownloads.insert(id) }
            // A freshly loaded model is used when the user has not chosen one before. Apple's
            // language pack is no such choice: it would stand in the way of the model the user
            // loads next.
            if installed, id != .apple, self.applied.engine == nil {
                self.model.change { $0.engine = id }
            }
            await self.coordinator.refresh()
            await self.refreshModels()
            self.prepareWorker.request()
        }
    }

    /// Says whether another app named LocDict runs, now and whenever an app starts or ends.
    private func watchForPreviousApp() {
        lookForPreviousApp()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lookForPreviousApp() }
            })
        }
    }

    private func lookForPreviousApp() {
        model.previousAppIsRunning = NSWorkspace.shared.runningApplications.contains {
            $0.localizedName == "LocDict" && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        }
    }

    private typealias Fetch = @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void

    /// How a model gets onto this Mac: its files from the list that ships with the app, or, for
    /// Apple's recognition, the language pack that macOS downloads itself.
    private func fetch(for id: EngineID) -> Fetch? {
        if id == .apple {
            let language = applied.language
            return { [registry] onProgress in
                guard let engine = await registry.engine(.apple) as? AppleSpeechEngine else {
                    throw EngineError.notInstalled
                }
                try await engine.installLanguagePack(for: language, onProgress: onProgress)
            }
        }
        guard let manifest = try? ModelManifest.bundled(for: id) else { return nil }
        return { [downloader] onProgress in
            try await downloader.download(manifest) { progress in
                onProgress(progress.totalBytes > 0 ? Double(progress.receivedBytes) / Double(progress.totalBytes) : 0)
            }
        }
    }

    private func remove(_ id: EngineID) {
        guard downloads[id] == nil, !removals.contains(id), let manifest = try? ModelManifest.bundled(for: id)
        else { return }
        // Until the removal is over (it may wait for a load to end), a second click does nothing.
        removals.insert(id)
        show(.removing, for: id)
        Task {
            do {
                // The model is taken out of use first: nothing reads its files while they go.
                try await registry.remove(id) { [modelStore] in try modelStore.remove(manifest) }
                log.record(LogEvent("model.removed", LogField("model", .engine(id))))
            } catch {
                log.record(LogEvent("model.remove-failed", LogField("model", .engine(id))))
            }
            removals.remove(id)
            if applied.engine == id {
                model.change { $0.engine = nil }
            }
            await coordinator.refresh()
            await refreshModels()
        }
    }

    // MARK: - Having the selected model ready

    /// One run of `prepareWorker`: makes the selected model ready for the next dictation and shows
    /// that. Missing files are downloaded, then the model is loaded into memory, whatever its
    /// size. This happens when the app starts and when the choice changes, not at the first
    /// dictation: the user should see it coming.
    private func prepareSelectedModel() async {
        preparesAgainWhenIdle = isWorking
        let id = model.selectedModel
        let language = applied.language
        guard let engine = await registry.engine(id) else {
            model.preparation = nil
            return
        }
        let readiness = await engine.readiness(for: language)
        // The user chose another model or language meanwhile: the answer is about something else.
        // What is chosen now is prepared by the run that this change asked for.
        guard id == model.selectedModel, language == applied.language else {
            prepareWorker.request()
            return
        }
        let plan = PreparationPlan(for: PreparationSituation(
            readiness: readiness,
            setupFinished: model.setupFinished,
            chosenByUser: applied.engine != nil,
            supportsLanguage: canWork(id, in: language),
            downloadFailed: failedDownloads.contains(id),
            downloadRunning: downloads[id] != nil))
        if plan.unloadsOthers { await registry.unloadAll(except: id) }
        // Once more after waiting for the other models.
        guard id == model.selectedModel, language == applied.language else {
            prepareWorker.request()
            return
        }
        switch plan.step {
        case .nothing:
            model.preparation = nil
        case .load:
            showPreparation(.loading(id), ifSelected: id)
            do {
                try await engine.load()
                model.preparation = nil
            } catch {
                log.record(LogEvent("model.load-failed", LogField("model", .engine(id))))
                model.preparation = nil
                showPreparation(.failed(id), ifSelected: id)
            }
            await refreshModels()
        case .download:
            // Shows its progress and asks for the next run when it is done.
            install(id)
        case .waitForDownload:
            break
        case .showFailure:
            // Not in the indicator during the setup, which has its own window.
            model.preparation = nil
            showPreparation(.failed(id), ifSelected: id)
        }
    }

    private func canWork(_ id: EngineID, in language: LanguageChoice) -> Bool {
        guard case .fixed(let fixed) = language else { return true }
        return ModelCatalog.standard.descriptor(for: id)?.languages.includes(fixed) ?? true
    }

    private var isWorking: Bool {
        model.phase != .idle || model.transcriptionsForPrograms > 0
    }

    /// Calls `workChanged` whenever a dictation or a job for a program begins or ends.
    private func watchWork() {
        withObservationTracking {
            _ = model.phase
            _ = model.transcriptionsForPrograms
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.workChanged()
                self?.watchWork()
            }
        }
    }

    /// When the work is over, the preparation is brought up to date where it can be behind: a
    /// model that was let go may have been loaded again, and one that failed to load at the start
    /// may be ready now, because the dictation loaded it.
    private func workChanged() {
        guard !isWorking else { return }
        var failed = false
        if case .failed = model.preparation { failed = true }
        guard preparesAgainWhenIdle || failed else { return }
        preparesAgainWhenIdle = false
        prepareWorker.request()
    }

    /// During the setup only that a model is being loaded: its window says so, and the status
    /// line adds it to a dictation started meanwhile. Downloads and failures have their place in
    /// the list of models there.
    private func showPreparation(_ preparation: ModelPreparation, ifSelected id: EngineID) {
        guard model.selectedModel == id else { return }
        var isLoading = false
        if case .loading = preparation { isLoading = true }
        guard model.setupFinished || isLoading else { return }
        model.preparation = preparation
    }

    private func refreshMicrophones() {
        Task {
            let devices = await withCheckedContinuation { continuation in
                audioQuestions.async { continuation.resume(returning: InputDevices.current().all) }
            }
            model.microphones = devices
        }
    }

    // MARK: - Actions of the windows

    private func makeActions() -> AppActions {
        var actions = AppActions()
        actions.settingsChanged = { [unowned self] in settingsChanged($0) }
        actions.installModel = { [unowned self] in install($0) }
        actions.cancelInstall = { [unowned self] in downloads[$0]?.cancel() }
        actions.removeModel = { [unowned self] in remove($0) }

        actions.askForPermission = { [unowned self] permission in
            Task {
                switch permission {
                case .microphone: _ = await PermissionRequest.askForMicrophone()
                case .insertion: PermissionRequest.askForInsertion()
                case .inputMonitoring: PermissionRequest.askForInputMonitoring()
                }
                model.permissions = PermissionStatus.current()
            }
        }
        actions.openSystemSettings = { _ = PermissionRequest.openSystemSettings(for: $0) }
        actions.refreshPermissions = { [unowned self] in
            model.permissions = PermissionStatus.current()
            refreshMicrophones()
        }

        actions.setStartsAtLogin = { [unowned self] on in
            do {
                if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                log.record(LogEvent("login-item.failed"))
            }
            model.startsAtLogin = SMAppService.mainApp.status == .enabled
        }
        actions.checkVocabulary = { [unowned self] in
            let file = paths.vocabulary
            Task {
                // Not on the main actor: the file may lie on a drive that answers slowly.
                let problems = await Task.detached {
                    let contents = (try? Data(contentsOf: file)).flatMap { Vocabulary.text(of: $0) }
                    return contents.map { Vocabulary.malformedLines(in: $0.text).count } ?? 0
                }.value
                model.vocabularyProblems = problems
            }
        }
        actions.vocabularyText = { [unowned self] in try? await vocabulary.text() }
        actions.saveVocabulary = { [unowned self] text in
            guard (try? await vocabulary.replace(with: text)) != nil else { return false }
            await coordinator.refresh()
            return true
        }

        actions.addVocabularyRule = { [unowned self] spoken, written in
            Task {
                // Like a list with one rule: a word the list knows already keeps its rule. A second
                // rule for it would never take effect and would only look as if it had been added.
                let rule = VocabularyRule(spoken: spoken, written: written)
                guard !Vocabulary.line(for: rule).isEmpty,
                      let added = try? await vocabulary.merge(Vocabulary(rules: [rule]))
                else {
                    model.vocabularyChange = .failed
                    return
                }
                model.vocabularyChange = added > 0 ? .added(added) : .exists(spoken)
                await coordinator.refresh()
            }
        }
        actions.importVocabulary = { [unowned self] file in
            Task {
                // The file is the user's choice. Its words are read, never logged.
                // Lists come from many editors, also from Windows: the encoding is found out.
                // Not on the main actor: the file may lie on a drive that answers slowly.
                let read = await Task.detached { () -> Vocabulary? in
                    guard let data = try? Data(contentsOf: file),
                          let contents = Vocabulary.text(of: data, foreign: true) else { return nil }
                    return Vocabulary(parsing: contents.text)
                }.value
                guard let list = read else {
                    model.vocabularyChange = .failed
                    return
                }
                guard !list.rules.isEmpty else {
                    model.vocabularyChange = .nothingFound
                    return
                }
                guard let added = try? await vocabulary.merge(list) else {
                    model.vocabularyChange = .failed
                    return
                }
                model.vocabularyChange = .added(added)
                await coordinator.refresh()
            }
        }
        actions.playSampleSound = { [unowned self] in sounds.playSample() }
        actions.resetPermissions = { [unowned self] in
            guard let identifier = Bundle.main.bundleIdentifier else { return }
            Task {
                await stop()
                // Only the entries of this app, by its own identifier.
                let reset = Process()
                reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                reset.arguments = ["reset", "All", identifier]
                try? reset.run()
                reset.waitUntilExit()
                // The setup leads through the permissions again after the restart.
                try? FileManager.default.removeItem(at: paths.setupFinished)
                // The system applies the reset to a new process only.
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                NSApplication.shared.terminate(nil)
            }
        }

        actions.createAccess = { [unowned self] name, mayTranscribe in
            let request = UUID()
            model.accessRequest = request
            model.newAccessFailed = false
            Task {
                do {
                    let created = try await agent.createAccess(name: name, mayTranscribe: mayTranscribe)
                    if model.accessRequest == request {
                        model.newAccessKey = created.key.text
                    } else {
                        // The window that asked is closed. Nobody has seen the key, so the access
                        // goes again, and the key can never turn up in a window for another program.
                        try? await agent.removeAccess(created.grant.id)
                    }
                } catch {
                    log.record(LogEvent("agent.access-not-saved"))
                    // Said in the window that asked: there is no access, and nothing is waiting to be saved.
                    if model.accessRequest == request { model.newAccessFailed = true }
                }
                await refreshAccesses()
            }
        }
        actions.revokeAccess = { [unowned self] id in
            Task {
                do {
                    try await agent.removeAccess(id)
                } catch {
                    // The access is locked out at once, but the file still holds it.
                    log.record(LogEvent("agent.access-not-saved"))
                }
                await refreshAccesses()
            }
        }
        actions.retrySaving = { [unowned self] in
            saveWorker.request()
        }

        actions.copyLastDictation = { [unowned self] in
            Task {
                let copied = await delivery.copyLastText()
                // Told in both cases: the user must not paste something else and take it for the dictation.
                model.notice = ShownNotice(copied ? .lastTextCopied : .clipboardUnavailable)
                if !copied { log.record(LogEvent("last-text.not-copied")) }
            }
        }

        actions.copyAccessKey = { key in
            // Marked as confidential and kept on this Mac: clipboard managers skip it, and it is not
            // handed to other devices.
            let pasteboard = NSPasteboard.general
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            pasteboard.setString(key, forType: .string)
            pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        }

        actions.listenForTestDictation = { [unowned self] in startTrigger() }
        actions.finishSetup = { [unowned self] in
            model.setupFinished = true
            try? PrivateFile(paths.setupFinished).write(Data())
            saveWorker.request()
            prepareWorker.request()
            startTrigger()
        }
        actions.dismissNotice = { [unowned self] in model.notice = nil }
        actions.quit = { NSApplication.shared.terminate(nil) }
        return actions
    }
}
