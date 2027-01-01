import FluidAudio

/// Global switches of the FluidAudio library.
///
/// Every engine calls `apply()` before anything else of the library. The library keeps these
/// switches in global variables, so they are written once and never changed afterwards.
enum FluidAudioSetup {
    static func apply() { _ = once }

    private static let once: Void = {
        // The library must neither download nor delete models; `ModelStore` alone does that.
        ModelHub.offlineMode = true
        // Lower levels can contain recognized text or the user's words.
        AppLogger.minimumLevel = .error
        AppLogger.mirrorsToConsole = false
    }()
}
