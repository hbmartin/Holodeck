// swift-tools-version: 6.2
import PackageDescription

let macOS = TargetDependencyCondition.when(platforms: [.macOS])
let dependencies = Target.Dependency.product(name: "Dependencies", package: "swift-dependencies")
let clocks = Target.Dependency.product(name: "Clocks", package: "swift-clocks")
let runtime = Target.Dependency.product(name: "MetalShaderRuntime", package: "MetalShaderRuntime")

// Layers: MetalShaderRuntime <- Catalog <- RequestModel <- {Viewer, LAN}; LAN <- Host (macOS).
// HolodeckCore re-exports the app-facing modules; the CLI builds from HolodeckTooling alone.
let package = Package(
    name: "HolodeckCore",
    platforms: [.macOS(.v15), .tvOS(.v26)],
    products: [.library(name: "HolodeckCore", targets: ["HolodeckCore"]),
               .executable(name: "holodeck-shader-tool", targets: ["HolodeckShaderTool"])],
    dependencies: [
        .package(url: "https://github.com/pointfreeco/swift-dependencies", from: "1.17.1"),
        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.1.1"),
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.1"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
        .package(path: "../Packages/MetalShaderRuntime")
    ],
    targets: [
        .target(name: "HolodeckCatalog", dependencies: [runtime, dependencies, clocks]),
        .target(name: "HolodeckRequestModel", dependencies: ["HolodeckCatalog", runtime]),
        .target(name: "HolodeckViewer", dependencies: [
            "HolodeckCatalog", "HolodeckRequestModel", runtime, dependencies,
            .product(name: "IssueReporting", package: "swift-issue-reporting")
        ]),
        .target(name: "HolodeckLAN", dependencies: ["HolodeckCatalog", "HolodeckRequestModel", dependencies, clocks]),
        .target(name: "HolodeckHost", dependencies: [
            "HolodeckCatalog", "HolodeckRequestModel", "HolodeckLAN", dependencies, clocks,
            .product(name: "X509", package: "swift-certificates", condition: macOS)
        ], resources: [.copy("Resources/shader_requests.py"), .copy("Resources/shader_processes.py")]),
        .target(name: "HolodeckTooling", dependencies: [
            "HolodeckCatalog", runtime,
            .product(name: "MetalShaderRuntimeCLI", package: "MetalShaderRuntime", condition: macOS)
        ], resources: [.copy("Resources/shader_checker.pyz"), .copy("Resources/shader_checker.lock.json")]),
        .target(name: "HolodeckCore", dependencies: [
            "HolodeckCatalog", "HolodeckRequestModel", "HolodeckViewer", "HolodeckLAN",
            .target(name: "HolodeckHost", condition: macOS), runtime
        ]),
        .executableTarget(name: "HolodeckShaderTool", dependencies: ["HolodeckTooling"]),

        // Recorded fixtures and gates shared by the test targets; it uses package API only.
        .target(name: "HolodeckTestSupport", dependencies: ["HolodeckCatalog", clocks],
                path: "Tests/HolodeckTestSupport", resources: [.copy("TestSupport")]),
        .testTarget(name: "HolodeckCatalogTests", dependencies: ["HolodeckCatalog", "HolodeckTestSupport", runtime, dependencies, clocks]),
        .testTarget(name: "HolodeckViewerTests", dependencies: [
            "HolodeckViewer", "HolodeckCatalog", "HolodeckRequestModel", "HolodeckLAN", "HolodeckTestSupport", runtime, dependencies, clocks
        ]),
        .testTarget(name: "HolodeckLANTests", dependencies: [
            "HolodeckLAN", "HolodeckCatalog", "HolodeckRequestModel", "HolodeckTestSupport", dependencies, clocks
        ]),
        // Request tests drive the built holodeck-shader-tool, so the executable is a dependency.
        .testTarget(name: "HolodeckHostTests", dependencies: [
            .target(name: "HolodeckHost", condition: macOS), "HolodeckLAN", "HolodeckCatalog", "HolodeckRequestModel",
            "HolodeckViewer", "HolodeckTooling", "HolodeckShaderTool", "HolodeckTestSupport", runtime, dependencies, clocks
        ]),
        .testTarget(name: "HolodeckToolingTests", dependencies: ["HolodeckTooling", "HolodeckShaderTool", "HolodeckTestSupport", runtime])
    ]
)
