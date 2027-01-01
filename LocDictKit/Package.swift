// swift-tools-version: 6.2
import PackageDescription

// All application logic lives in this package. The app target in the Xcode project
// only assembles these modules and provides the user interface.
//
// Dependency rule: every module depends on LocDictCore only. Nothing depends on the app.

// Our own code builds without warnings. (Applies to these targets only, not to dependencies.)
let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "LocDictKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "LocDictCore", targets: ["LocDictCore"]),
        .library(name: "LocDictAudio", targets: ["LocDictAudio"]),
        .library(name: "LocDictEngines", targets: ["LocDictEngines"]),
        .library(name: "LocDictDesktop", targets: ["LocDictDesktop"]),
        .library(name: "LocDictAgent", targets: ["LocDictAgent"]),
        .executable(name: "locdict-bench", targets: ["LocDictBench"]),
    ],
    dependencies: [
        // Runs the additional speech models with Core ML. Pinned to an exact version; only the
        // recognition part is used: the traits for speech output, speaker separation and text
        // normalization are switched off.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.8", traits: []),
    ],
    targets: [
        // Pure logic: dictation state machine, text processing, model catalog, all protocols.
        .target(name: "LocDictCore", swiftSettings: strict),
        // Microphone capture, device selection.
        .target(name: "LocDictAudio", dependencies: ["LocDictCore"], swiftSettings: strict),
        // Speech engines (Apple, FluidAudio) and the model store.
        .target(
            name: "LocDictEngines",
            dependencies: ["LocDictCore", .product(name: "FluidAudio", package: "FluidAudio")],
            resources: [.process("Resources")],
            swiftSettings: strict),
        // Hotkeys, text insertion, permissions.
        .target(name: "LocDictDesktop", dependencies: ["LocDictCore"], swiftSettings: strict),
        // Local interface for agents and other programs: wire format and the in-app endpoint.
        .target(name: "LocDictAgent", dependencies: ["LocDictCore"], swiftSettings: strict),

        // Measuring tool: recognition quality and speed of the engines on a folder of recordings.
        // Not part of the app; it makes the model comparison repeatable for everyone.
        .target(name: "LocDictBenchKit", dependencies: ["LocDictCore"], swiftSettings: strict),
        .executableTarget(
            name: "LocDictBench",
            dependencies: ["LocDictBenchKit", "LocDictCore", "LocDictEngines", "LocDictAgent"],
            swiftSettings: strict),
        .testTarget(name: "LocDictCoreTests", dependencies: ["LocDictCore"], swiftSettings: strict),
        .testTarget(name: "LocDictBenchKitTests", dependencies: ["LocDictBenchKit", "LocDictCore"], swiftSettings: strict),
        .testTarget(name: "LocDictEnginesTests", dependencies: ["LocDictEngines", "LocDictCore"], swiftSettings: strict),
        .testTarget(name: "LocDictAgentTests", dependencies: ["LocDictAgent", "LocDictCore"], swiftSettings: strict),
        .testTarget(name: "LocDictAudioTests", dependencies: ["LocDictAudio", "LocDictCore"], swiftSettings: strict),
        .testTarget(name: "LocDictDesktopTests", dependencies: ["LocDictDesktop", "LocDictCore"], swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
