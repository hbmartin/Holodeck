import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

nonisolated enum RequestScreenshot {
    static let canvasWidth = 1280
    static let canvasHeight = 720
    static let maximumReadbackPixels = 16_777_216

    static func fittedRect(width: Int, height: Int) -> CGRect {
        let scale = min(Double(canvasWidth) / Double(width), Double(canvasHeight) / Double(height))
        let fittedWidth = max(1, Int((Double(width) * scale).rounded()))
        let fittedHeight = max(1, Int((Double(height) * scale).rounded()))
        let horizontalPadding = canvasWidth - fittedWidth
        let verticalPadding = canvasHeight - fittedHeight
        // Fill the canvas when rounding would leave a single pixel of padding.
        if horizontalPadding + verticalPadding == 1 {
            return CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)
        }
        return CGRect(x: horizontalPadding / 2, y: verticalPadding / 2, width: fittedWidth, height: fittedHeight)
    }

    static func encode(pixels: Data, width: Int, height: Int, bytesPerRow: Int, contentRect: CGRect? = nil) throws -> Data {
        guard width > 0, height > 0, width <= maximumReadbackPixels / height,
              pixels.count == bytesPerRow * height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let context = CGContext(data: nil, width: canvasWidth, height: canvasHeight,
                                      bitsPerComponent: 8, bytesPerRow: canvasWidth * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ShaderRequestError.unavailable("Unable to capture screenshot.")
        }
        let rect = contentRect ?? fittedRect(width: width, height: height)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
        context.setBlendMode(.copy)
        context.interpolationQuality = rect.width == CGFloat(width) && rect.height == CGFloat(height) ? .none : .high
        context.draw(image, in: rect)
        guard let resized = context.makeImage() else { throw ShaderRequestError.invalidRequest }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ShaderRequestError.invalidRequest
        }
        CGImageDestinationAddImage(destination, resized, nil)
        guard CGImageDestinationFinalize(destination) else { throw ShaderRequestError.invalidRequest }
        return data as Data
    }
}
