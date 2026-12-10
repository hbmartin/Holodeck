// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MetalShaderRuntime",
    platforms: [.macOS(.v15), .tvOS(.v26)],
    products: [
        .library(name: "MetalShaderRuntime", targets: ["MetalShaderRuntime"]),
        .library(name: "MetalShaderRuntimeUI", targets: ["MetalShaderRuntimeUI"]),
        .library(name: "MetalShaderRuntimeCLI", targets: ["MetalShaderRuntimeCLI"]),
        .executable(name: "metal-shader-tool", targets: ["MetalShaderTool"])
    ],
    targets: [
        .target(name: "MetalShaderRuntime"),
        .target(name: "MetalShaderRuntimeUI", dependencies: ["MetalShaderRuntime"]),
        .target(name: "MetalShaderRuntimeCLI", dependencies: ["MetalShaderRuntime"]),
        .executableTarget(name: "MetalShaderTool", dependencies: ["MetalShaderRuntimeCLI"]),
        .testTarget(name: "MetalShaderRuntimeTests", dependencies: ["MetalShaderRuntime", "MetalShaderRuntimeCLI"])
    ]
)
