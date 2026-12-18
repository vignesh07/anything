// swift-tools-version:5.9
import PackageDescription

// Architecture rule enforced by the dependency graph:
// the UI app (Anything) never links RenderKit. All file parsing lives in
// RenderKit and runs only inside the sandboxed AnythingRenderer XPC service.
let package = Package(
    name: "Anything",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "Shared"),
        .target(name: "FastScan", cSettings: [.unsafeFlags(["-O3"])]),
        .target(name: "RenderKit", dependencies: ["Shared", "FastScan"]),
        .executableTarget(name: "AnythingRenderer", dependencies: ["RenderKit", "Shared"]),
        .executableTarget(name: "Anything", dependencies: ["Shared"]),
        .executableTarget(name: "AnythingBench", dependencies: ["RenderKit"]),
        .testTarget(name: "RenderKitTests", dependencies: ["RenderKit", "Shared"]),
    ]
)
