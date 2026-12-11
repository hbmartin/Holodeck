#if os(macOS)
import Foundation
import Metal
import MetalShaderRuntime

/// `render SOURCE OUTPUT [--width N --height N --time SECONDS]`: renders one frame of a
/// Metal source library offscreen and writes it as an sRGB PNG.
public enum RenderCommand {
    /// - Parameter usage: The error to throw when the arguments do not match the command.
    public static func run(arguments args: [String], usage: () -> any Error) throws {
        guard args.count >= 2, (args.count - 2) % 2 == 0 else { throw usage() }
        var width = 1280, height = 720
        var time: Float = 3
        for index in stride(from: 2, to: args.count, by: 2) {
            switch args[index] {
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
        let frame = try renderer.render(time: time)
        try ShaderPNG.encode(pixels: frame.pixels, bytesPerRow: frame.bytesPerRow, width: width, height: height)
            .write(to: URL(fileURLWithPath: args[1]), options: .atomic)
    }
}
#endif
