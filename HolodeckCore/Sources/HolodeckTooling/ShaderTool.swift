#if os(macOS)
import Foundation
import MetalShaderRuntime
import MetalShaderRuntimeCLI

public enum ShaderTool {
    public static let version = "1.1.0"

    public static func run(arguments: [String]) throws {
        if arguments == ["--version"] { print("holodeck-shader-tool \(version)"); return }
        guard let command = arguments.first else { throw usage() }
        let args = Array(arguments.dropFirst())
        if command == "library" { try ShaderLibraryTool.run(arguments: args); return }
        if command == "probe" { try RegressionProbe.run(arguments: args, toolName: "holodeck-shader-tool"); return }
        guard command == "render" else { throw usage() }
        try RenderCommand.run(arguments: args, usage: usage)
    }

    private static func usage() -> ShaderRuntimeError {
        ShaderRuntimeError("Usage: holodeck-shader-tool --version | library info|artifact-info|validate|assemble|render ... [--python ABSOLUTE_PATH] | render SOURCE OUTPUT [--width N --height N --time SECONDS --day-seconds N --year-fraction N --sun-altitude RAD --sun-azimuth RAD] [--report-environment] | probe render|compute SOURCE SAMPLES_JSON RESULT_JSON")
    }
}
#endif
