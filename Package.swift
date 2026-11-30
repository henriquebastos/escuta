// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "vo",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "vo", targets: ["vo"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // No traits. The default TTS trait adds a SwiftPM resource bundle that a bare
        // Mach-O cannot ship, NemoTextProcessing adds a Rust staticlib, and vo needs
        // only ASR and VAD. FluidAudio honours the opt-out from tools 6.2 on.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.5", traits: [])
    ],
    targets: [
        // Objective-C only because Swift cannot catch an NSException, which AVFAudio
        // raises on a tap format mismatch. See Sources/VoObjC/include/VoObjC.h.
        .target(
            name: "VoObjC",
            path: "Sources/VoObjC"
        ),
        .executableTarget(
            name: "vo",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                "VoObjC"
            ],
            path: "Sources/vo"
        ),
        .testTarget(
            name: "voTests",
            dependencies: ["vo", "VoObjC"],
            path: "Tests/voTests"
        )
    ]
)
