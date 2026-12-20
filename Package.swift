// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "tsumugi",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "TsumugiCore", targets: ["TsumugiCore"]),
        .library(name: "TsumugiNative", targets: ["TsumugiNative"]),
        .executable(name: "tsumugi-dev", targets: ["TsumugiDevHarness"]),
        .executable(name: "tsumugi-worker", targets: ["TsumugiWorker"]),
        .executable(name: "shiina-gui", targets: ["ShiinaGUIApp"]),
    ],
    dependencies: [
        // LS-EEND streaming diarization, Apache-2.0 code, MIT model weights (dihard3/100ms).
        .package(
            url: "https://github.com/FluidInference/FluidAudio",
            revision: "c95fd7a2b744a70d6c58631093d5b6f8eabc81cd"
        )
    ],
    targets: [
        // Contracts + orchestration. Foundation + Accelerate + AVFoundation; no adapter imports.
        .target(name: "TsumugiCore"),
        // Core Audio capture (process tap, input devices, file input, conversion).
        .target(name: "TsumugiAudio", dependencies: ["TsumugiCore"]),
        // Apple SpeechAnalyzer adapter (asset management, transcriber streams).
        .target(name: "TsumugiAppleSpeech", dependencies: ["TsumugiCore"]),
        // JSONL journal, session metadata, export projections.
        .target(name: "TsumugiStorage", dependencies: ["TsumugiCore"]),
        // Optional FluidAudio streaming diarization adapter + fail-open guard.
        .target(name: "TsumugiDiarization", dependencies: [
            "TsumugiCore",
            .product(name: "FluidAudio", package: "FluidAudio"),
        ]),
        // Composition root: public factory wiring concrete adapters.
        .target(name: "TsumugiNative", dependencies: [
            "TsumugiCore", "TsumugiAudio", "TsumugiAppleSpeech", "TsumugiStorage", "TsumugiDiarization",
        ]),
        // stdio JSON-RPC worker: wire DTO projection, framing,
        // dispatcher, session bridge. Consumes only public Core/Native API.
        .target(name: "TsumugiRPC", dependencies: [
            "TsumugiCore", "TsumugiNative", "TsumugiStorage", "TsumugiAudio",
        ]),
        // tsumugi-worker executable: bootstrap, signal handling, stdio drains.
        .executableTarget(name: "TsumugiWorker", dependencies: [
            "TsumugiRPC", "TsumugiNative", "TsumugiCore",
        ]),
        // Non-interactive verification executable. Public-API consumer only.
        .executableTarget(name: "TsumugiDevHarness", dependencies: [
            "TsumugiNative", "TsumugiCore", "TsumugiStorage",
        ]),
        // Native GUI client: direct library consumer with SwiftUI views.
        .target(name: "ShiinaGUI", dependencies: [
            "TsumugiCore", "TsumugiNative", "TsumugiAudio", "TsumugiAppleSpeech",
        ]),
        // Thin @main wrapper so the GUI model remains importable by tests.
        .executableTarget(name: "ShiinaGUIApp", dependencies: ["ShiinaGUI"]),
        .testTarget(name: "TsumugiCoreTests", dependencies: ["TsumugiCore"]),
        .testTarget(name: "TsumugiAudioTests", dependencies: ["TsumugiAudio", "TsumugiCore"]),
        .testTarget(name: "TsumugiStorageTests", dependencies: ["TsumugiStorage", "TsumugiCore"]),
        .testTarget(
            name: "TsumugiNativeTests", dependencies: ["TsumugiNative", "TsumugiCore", "TsumugiAudio"]),
        .testTarget(name: "TsumugiDevHarnessTests", dependencies: ["TsumugiDevHarness", "TsumugiNative"]),
        .testTarget(name: "TsumugiRPCTests", dependencies: ["TsumugiRPC", "TsumugiWorker", "TsumugiCore"]),
        .testTarget(name: "TsumugiIntegrationTests", dependencies: ["TsumugiNative", "TsumugiCore"]),
        .testTarget(name: "ShiinaGUITests", dependencies: ["ShiinaGUI", "TsumugiCore", "TsumugiAudio"]),
    ],
    swiftLanguageModes: [.v6]
)
