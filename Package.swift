// swift-tools-version:5.9
import PackageDescription

// Architecture rule enforced by the dependency graph:
// the UI app (Anything) never links RenderKit. All file parsing lives in
// RenderKit and runs only inside the sandboxed AnythingRenderer XPC service.
let package = Package(
    name: "Anything",
    platforms: [.macOS(.v13)],
    dependencies: [
        // The one outside component: installing an update means replacing the app from outside its
        // sandbox, and that is better done by the updater every Mac app uses than by a new one.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .target(name: "Shared"),
        .target(name: "FastScan", cSettings: [.unsafeFlags(["-O3"])]),
        .target(name: "RenderKit", dependencies: ["Shared", "FastScan"]),
        .executableTarget(name: "AnythingRenderer", dependencies: ["RenderKit", "Shared"]),
        .executableTarget(
            name: "Anything",
            dependencies: ["Shared", .product(name: "Sparkle", package: "Sparkle")],
            // The framework is put in the bundle's Frameworks folder by scripts/build-app.sh.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .executableTarget(name: "AnythingBench", dependencies: ["RenderKit"]),
        .testTarget(name: "RenderKitTests", dependencies: ["RenderKit", "Shared"]),
    ]
)
