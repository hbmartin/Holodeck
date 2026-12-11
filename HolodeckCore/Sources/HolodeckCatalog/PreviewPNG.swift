#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import MetalShaderRuntime

/// Catalog preview images: 1280×720 PNGs within the catalog size limit.
package enum PreviewPNG {
    package static func isValid(_ png: Data) -> Bool {
        guard png.count <= CatalogLimits.previewBytes, png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        return image.width == 1280 && image.height == 720
    }

    package static func gradient(colors: [[Float]]) throws -> Data {
        guard colors.count == 2, colors.allSatisfy({ $0.count == 3 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } }) else {
            throw ShaderRuntimeError("Invalid gradient colors")
        }
        let width = 1280, height = 720
        var row = [UInt8](repeating: 255, count: width * 4)
        for x in 0..<width {
            let t = Float(x) / Float(width - 1)
            for channel in 0..<3 {
                row[x * 4 + 2 - channel] = UInt8((255 * (colors[0][channel] * (1 - t) + colors[1][channel] * t)).rounded())
            }
        }
        var pixels = Data(capacity: width * height * 4)
        for _ in 0..<height { pixels.append(contentsOf: row) }
        return try ShaderPNG.encode(pixels: pixels, bytesPerRow: width * 4, width: width, height: height)
    }
}
#endif
