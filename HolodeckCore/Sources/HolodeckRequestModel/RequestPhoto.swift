import CoreGraphics
import Foundation
import ImageIO

/// The reference picture a person takes for a request: a small JPEG without location or camera metadata.
nonisolated public enum RequestPhoto {
    public static let filename = "photo.jpg"
    package static let maximumDimension = 1536
    /// Keeps the largest screenshot, source and photo within one local network message.
    package static let maximumBytes = 1_000_000

    /// Turns the picture upright, shrinks it and encodes it for sending.
    public static func encode(_ picture: Data) throws -> Data {
        let unreadable = ShaderRequestError.unavailable("Couldn’t use that photo. Take another one.")
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maximumDimension]
        guard let source = CGImageSourceCreateWithData(picture as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw unreadable }
        // Only the redrawn pixels are encoded, so nothing the camera attached can follow them.
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = canvas.makeImage() else { throw unreadable }
        for quality in [0.85, 0.7, 0.5, 0.3, 0.1] {
            let jpeg = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { throw unreadable }
            CGImageDestinationAddImage(destination, pixels, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw unreadable }
            if jpeg.length <= maximumBytes { return jpeg as Data }
        }
        throw unreadable
    }

    static func validate(_ photo: Data) throws {
        guard photo.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(photo as CFData, nil), CGImageSourceGetCount(source) == 1,
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...maximumDimension).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...maximumDimension).contains(height) else {
            throw ShaderRequestError.invalidRequest
        }
    }
}
