import Foundation

#if os(macOS)
import MetalShaderRuntime
import MetalShaderRuntimeCLI

let toolName = "metal-shader-tool"
let version = "1.0.0"
let usage = ShaderRuntimeError(
    "Usage: \(toolName) --version | render SOURCE OUTPUT [--width N --height N --time SECONDS --day-seconds N --year-fraction N --sun-altitude RAD --sun-azimuth RAD] | probe render|compute SOURCE SAMPLES_JSON RESULT_JSON")

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments.first {
    case "--version" where arguments.count == 1:
        print("\(toolName) \(version)")
    case "render":
        try RenderCommand.run(arguments: Array(arguments.dropFirst()), usage: { usage })
    case "probe":
        try RegressionProbe.run(arguments: Array(arguments.dropFirst()), toolName: toolName)
    default:
        throw usage
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
#else
FileHandle.standardError.write(Data("metal-shader-tool requires macOS.\n".utf8))
exit(1)
#endif
