#if os(macOS)
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Encodes BGRA8 sRGB frames from ``OffscreenRenderer`` as PNG.
public enum ShaderPNG {
    public static func encode(pixels: Data, bytesPerRow: Int, width: Int, height: Int) throws -> Data {
        try validateRenderDimensions(width: width, height: height)
        guard bytesPerRow == width * 4, pixels.count == bytesPerRow * height,
              let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow, space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ShaderRuntimeError("Unable to encode PNG")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ShaderRuntimeError("Unable to encode PNG")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ShaderRuntimeError("PNG encoding failed") }
        return data as Data
    }
}
#endif
