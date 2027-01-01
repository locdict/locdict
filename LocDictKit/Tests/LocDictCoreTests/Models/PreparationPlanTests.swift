import Testing
@testable import LocDictCore

@Suite struct PreparationPlanTests {
    static let unavailable: [EngineReadiness] = [
        .unavailable(.modelDamaged), .unavailable(.insufficientMemory), .unavailable(.systemTooOld),
        .unavailable(.other),
    ]

    /// A model the user chose, after the setup, with nothing in the way. Each test changes what it
    /// is about.
    private func plan(
        _ readiness: EngineReadiness, setupFinished: Bool = true, chosenByUser: Bool = true,
        supportsLanguage: Bool = true, downloadFailed: Bool = false, downloadRunning: Bool = false
    ) -> PreparationPlan {
        PreparationPlan(for: PreparationSituation(
            readiness: readiness, setupFinished: setupFinished, chosenByUser: chosenByUser,
            supportsLanguage: supportsLanguage, downloadFailed: downloadFailed, downloadRunning: downloadRunning))
    }

    // MARK: - Memory

    @Test(arguments: [EngineReadiness.ready, .installed])
    func aModelThatCanStartLetsTheOthersGo(readiness: EngineReadiness) {
        #expect(plan(readiness).unloadsOthers)
    }

    @Test(arguments: [EngineReadiness.notInstalled, .languageUnsupported] + unavailable)
    func aModelThatCannotStartLeavesItsStandInLoaded(readiness: EngineReadiness) {
        #expect(!plan(readiness).unloadsOthers)
    }

    @Test(arguments: [true, false])
    func anInstalledModelIsLoadedDuringTheSetupAsWell(setupFinished: Bool) {
        #expect(plan(.installed, setupFinished: setupFinished).step == .load)
    }

    @Test func anInstalledDefaultIsLoadedWithoutAChoice() {
        #expect(plan(.installed, chosenByUser: false).step == .load)
    }

    @Test func aReadyModelNeedsNothing() {
        #expect(plan(.ready).step == .nothing)
    }

    // MARK: - Downloading

    @Test func missingFilesOfAChosenModelAreDownloaded() {
        #expect(plan(.notInstalled).step == .download)
    }

    @Test func nothingIsDownloadedDuringTheSetup() {
        #expect(plan(.notInstalled, setupFinished: false).step == .nothing)
    }

    @Test func nothingIsDownloadedForAModelTheUserNeverChose() {
        #expect(plan(.notInstalled, chosenByUser: false).step == .nothing)
    }

    @Test func nothingIsDownloadedForAModelThatCannotDoTheLanguage() {
        #expect(plan(.notInstalled, supportsLanguage: false).step == .nothing)
    }

    @Test func aFailedDownloadIsShownAndNotRepeated() {
        #expect(plan(.notInstalled, downloadFailed: true).step == .showFailure)
    }

    /// An old failure is no news where nothing would be downloaded anyway.
    @Test func aFailedDownloadIsNotShownWhereNoneWouldStart() {
        #expect(plan(.notInstalled, setupFinished: false, downloadFailed: true).step == .nothing)
        #expect(plan(.notInstalled, chosenByUser: false, downloadFailed: true).step == .nothing)
        #expect(plan(.notInstalled, supportsLanguage: false, downloadFailed: true).step == .nothing)
    }

    @Test func aSecondDownloadIsNotStartedWhileOneRuns() {
        #expect(plan(.notInstalled, downloadRunning: true).step == .waitForDownload)
    }

    // MARK: - Models that cannot be used

    @Test(arguments: unavailable, [true, false])
    func aDamagedOrUnsuitableModelIsShownAsFailedAndNeverDownloaded(readiness: EngineReadiness, setupFinished: Bool) {
        #expect(plan(readiness, setupFinished: setupFinished).step == .showFailure)
    }

    @Test func aModelThatCannotDoTheLanguageIsNeitherLoadedNorShown() {
        #expect(plan(.languageUnsupported).step == .nothing)
        #expect(plan(.languageUnsupported, supportsLanguage: false).step == .nothing)
    }
}
