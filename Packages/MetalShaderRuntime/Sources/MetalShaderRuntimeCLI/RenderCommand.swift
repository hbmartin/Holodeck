#if os(macOS)
import Foundation
import Metal
import MetalShaderRuntime

/// `render SOURCE OUTPUT [--width N --height N --time SECONDS --day-seconds N --year-fraction N --sun-altitude RAD --sun-azimuth RAD] [--report-environment]`: renders one frame of a
/// Metal source library offscreen and writes it as an sRGB PNG.
public enum RenderCommand {
    /// - Parameter usage: The error to throw when the arguments do not match the command.
    public static func run(arguments args: [String], usage: () -> any Error) throws {
        let reportEnvironment = args.count > 2 && args.last == "--report-environment"
        let end = reportEnvironment ? args.count - 1 : args.count
        guard end >= 2, (end - 2) % 2 == 0 else { throw usage() }
        var width = 1280, height = 720
        var time: Float = 3
        var environment = ShaderEnvironmentUniforms.preview
        for index in stride(from: 2, to: end, by: 2) {
            func number(in range: ClosedRange<Float>) throws -> Float {
                guard let value = Float(args[index + 1]), range.contains(value) else {
                    throw ShaderRuntimeError("Invalid value for \(args[index])")
                }
                return value
            }
            switch args[index] {
            case "--day-seconds": environment.daySeconds = try number(in: 0...86400)
            case "--year-fraction": environment.yearFraction = try number(in: 0...1)
            case "--sun-altitude": environment.sunAltitude = try number(in: (-Float.pi / 2)...(Float.pi / 2))
            case "--sun-azimuth": environment.sunAzimuth = try number(in: 0...(2 * Float.pi))
            case "--width":
                guard let value = Int(args[index + 1]) else { throw ShaderRuntimeError("Invalid width") }
                width = value
            case "--height":
                guard let value = Int(args[index + 1]) else { throw ShaderRuntimeError("Invalid height") }
                height = value
            case "--time":
                guard let value = Float(args[index + 1]) else { throw ShaderRuntimeError("Invalid time") }
                time = value
            default: throw ShaderRuntimeError("Unknown option: \(args[index])")
            }
        }
        try validateRenderDimensions(width: width, height: height)
        try validateRenderTime(time)
        let context = try MetalContext(sourcePath: args[0])
        let renderer = try OffscreenRenderer(context: context, width: width, height: height, pixelFormat: .bgra8Unorm_srgb)
        let frame = try renderer.render(time: time, environment: environment)
        try ShaderPNG.encode(pixels: frame.pixels, bytesPerRow: frame.bytesPerRow, width: width, height: height)
            .write(to: URL(fileURLWithPath: args[1]), options: .atomic)
        if reportEnvironment { print("readsEnvironment=\(renderer.readsEnvironment)") }
    }
}
#endif
