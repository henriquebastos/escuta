// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "escuta",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "escuta", targets: ["App"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // No traits. The default TTS trait adds a SwiftPM resource bundle that a bare
        // Mach-O cannot ship, NemoTextProcessing adds a Rust staticlib, and Escuta needs
        // only ASR and VAD. FluidAudio honours the opt-out from tools 6.2 on.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.5", traits: []),
        // Only the WhisperKit product is linked. It brings ArgmaxCore, which vendors its
        // Hub client and tokenizers, and no other package than swift-argument-parser.
        .package(url: "https://github.com/argmaxinc/WhisperKit", exact: "1.1.1")
    ],
    targets: [
        // Objective-C only because Swift cannot catch an NSException, which AVFAudio
        // raises on a tap format mismatch. See Sources/ExceptionCatching/include/ExceptionCatching.h.
        .target(
            name: "ExceptionCatching",
            path: "Sources/ExceptionCatching"
        ),
        .executableTarget(
            name: "App",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                "ExceptionCatching"
            ],
            path: "Sources/App"
        ),
        .testTarget(
            name: "AppTests",
            dependencies: ["App", "ExceptionCatching"],
            path: "Tests/AppTests"
        )
    ]
)
