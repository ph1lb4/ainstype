// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AinstypeApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AinstypeApp", targets: ["AinstypeApp"]),
        .executable(name: "ainstype-eval", targets: ["AinstypeEval"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.1.1"),
        .package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.6.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        // Transcription logic shared by the app and the eval tool.
        .target(
            name: "AinstypeCore",
            dependencies: ["WhisperKit", "TOMLKit"],
            path: "Sources/AinstypeCore",
            // Silero VAD v6 (MIT), compiled CoreML model.
            resources: [.copy("Resources/silero-vad.mlmodelc")]
        ),
        .executableTarget(
            name: "AinstypeApp",
            dependencies: ["AinstypeCore", "WhisperKit", "TOMLKit", "Sparkle"],
            path: "Sources/AinstypeApp"
        ),
        // Offline transcription quality eval (see Eval/README.md).
        .executableTarget(
            name: "AinstypeEval",
            dependencies: ["AinstypeCore", "WhisperKit"],
            path: "Sources/AinstypeEval"
        ),
        .testTarget(
            name: "AinstypeAppTests",
            dependencies: ["AinstypeApp", "AinstypeCore"],
            path: "Tests/AinstypeAppTests"
        ),
    ]
)
