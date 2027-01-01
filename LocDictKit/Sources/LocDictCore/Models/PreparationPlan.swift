/// What is known about the selected model at the moment it is to be made ready.
public struct PreparationSituation: Sendable, Equatable {
    public var readiness: EngineReadiness
    public var setupFinished: Bool
    /// `false` for the default that is used as long as the user has not chosen a model.
    public var chosenByUser: Bool
    /// The model can work in the language that is set. Asked separately, because a model whose
    /// files are missing reports only that.
    public var supportsLanguage: Bool
    /// A download of this model failed since the app started.
    public var downloadFailed: Bool
    public var downloadRunning: Bool

    public init(
        readiness: EngineReadiness, setupFinished: Bool, chosenByUser: Bool, supportsLanguage: Bool,
        downloadFailed: Bool, downloadRunning: Bool
    ) {
        self.readiness = readiness
        self.setupFinished = setupFinished
        self.chosenByUser = chosenByUser
        self.supportsLanguage = supportsLanguage
        self.downloadFailed = downloadFailed
        self.downloadRunning = downloadRunning
    }
}

/// What to do so that the selected model is ready for the next dictation. Only the decision: the
/// app carries it out and shows it.
public struct PreparationPlan: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        /// Nothing to do and nothing to show.
        case nothing
        /// Load the model into memory.
        case load
        case download
        /// The download under way shows its own progress and asks for the next run when it is
        /// done. What is shown stays as it is.
        case waitForDownload
        /// Show that the model cannot be made ready. The user decides, in the list of models.
        case showFailure
    }

    /// The other models give their memory back.
    public let unloadsOthers: Bool
    public let step: Step

    public init(for situation: PreparationSituation) {
        // A model that is no longer chosen must not keep its memory. But when the chosen model
        // cannot start, another one stands in for it and stays loaded.
        unloadsOthers = situation.readiness.canStartDictation
        step = Self.step(for: situation)
    }

    private static func step(for situation: PreparationSituation) -> Step {
        switch situation.readiness {
        case .ready, .languageUnsupported:
            return .nothing
        case .installed:
            // During the setup as well, so that the first dictation there does not wait.
            return .load
        case .notInstalled:
            // Nothing is downloaded unasked during the setup (the offer of a model is a step of
            // its own there), for the default the user never chose (Apple's recognition and its
            // language pack), or for a model that cannot do the language that is set.
            guard situation.setupFinished, situation.chosenByUser, situation.supportsLanguage else { return .nothing }
            // Once per start of the app. After a failure the user decides.
            if situation.downloadFailed { return .showFailure }
            return situation.downloadRunning ? .waitForDownload : .download
        case .unavailable:
            // Damaged, or not for this Mac. Nothing is downloaded again unasked.
            return .showFailure
        }
    }
}
