// swift-tools-version: 6.2
import PackageDescription
import Foundation

let profilingEnabled = ProcessInfo.processInfo.environment["LOCAL_REWIND_PROFILING"] == "1"

let profilerPath = ProcessInfo.processInfo.environment["LOCAL_REWIND_PROFILER_PATH"] ?? "../stressTester"

let debuggingEnabled = ProcessInfo.processInfo.environment["LOCAL_REWIND_DEBUGGING"] == "1"

let appStore = ProcessInfo.processInfo.environment["LOCAL_REWIND_APP_STORE"] == "1"

let package = Package(
    name: "LocalRecorder",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "LocalRecorder", targets: ["LocalRecorder"])
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.32.3")),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3", traits: []),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", from: "2.4.1")
    ] + (profilingEnabled ? [.package(name: "LocalRewindStressTester", path: profilerPath)] : []),
    targets: [
        .systemLibrary(name: "CArchive"),
        .executableTarget(
            name: "LocalRecorder",
            dependencies: [
                "CArchive",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXGuidedGeneration", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "MLXEmbedders", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "MarkdownUI", package: "swift-markdown-ui")
            ] + (profilingEnabled ? [
                .product(name: "RecorderProfiling", package: "LocalRewindStressTester"),
                .product(name: "ProfilerTelemetry", package: "LocalRewindStressTester")
            ] : []),
            swiftSettings: (profilingEnabled ? [.define("LOCAL_REWIND_PROFILING")] : [])
                + (appStore ? [.define("LOCAL_REWIND_APP_STORE")] : [])
                + (debuggingEnabled ? [.define("LOCAL_REWIND_DEBUGGING")] : []),
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(name: "LocalRecorderTests", dependencies: [
            "LocalRecorder",
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "MLXGuidedGeneration", package: "mlx-swift-lm")
        ])
    ]
)
