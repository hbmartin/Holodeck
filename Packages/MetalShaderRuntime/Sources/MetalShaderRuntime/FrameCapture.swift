import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Why a frame capture failed. Apps can map these cases to their own wording.
nonisolated public enum FrameCaptureError: Error, LocalizedError, Sendable, Equatable {
    /// The renderer is paused or has no active program.
    case noActiveProgram
    /// Another capture is still finishing.
    case busy
    /// The renderer was paused before the capture could finish.
    case paused
    /// No frame was captured before the deadline.
    case timedOut
    /// A different program became active while capturing.
    case programChanged
    /// The drawable uses a pixel format the capture path does not read.
    case unsupportedPixelFormat
    /// The GPU resize pipeline could not be created.
    case resizePreparationFailed
    /// Resize pipeline creation did not finish in time.
    case resizePreparationTimedOut
    /// Resize pipeline creation stalled repeatedly; restarting the app may be required.
    case resizeRecoveryExhausted
    /// A capture texture or readback buffer could not be allocated.
    case allocationFailed
    /// The GPU did not complete the capture commands.
    case frameCaptureFailed
    /// The captured pixels do not describe a valid image.
    case invalidPixels
    /// The captured image could not be encoded as PNG.
    case encodingFailed
    /// The renderer was created without a capture canvas.
    case captureDisabled

    public var errorDescription: String? {
        switch self {
        case .noActiveProgram: "A playing shader is required to capture a frame."
        case .busy: "Another frame capture is finishing. Try again."
        case .paused: "Resume rendering and try capturing again."
        case .timedOut: "Couldn’t capture the playing shader. Try again."
        case .programChanged: "The shader changed while capturing it. Try again."
        case .unsupportedPixelFormat: "The frame capture uses an unsupported pixel format."
        case .resizePreparationFailed: "Couldn’t prepare resizing for this frame capture."
        case .resizePreparationTimedOut: "Frame capture timed out while waiting for resize setup. Try again."
        case .resizeRecoveryExhausted: "Frame capture resize setup is stalled. Restart the app."
        case .allocationFailed: "Unable to allocate frame capture."
        case .frameCaptureFailed: "Frame capture failed."
        case .invalidPixels: "Unable to capture the frame."
        case .encodingFailed: "Unable to encode the captured frame."
        case .captureDisabled: "Frame capture is not enabled for this renderer."
        }
    }
}

/// A presented frame of the active program, letterboxed into a ``CaptureCanvas`` and encoded as PNG.
nonisolated public struct CapturedFrame<Program: ShaderProgram>: Sendable {
    /// The program that rendered the frame.
    public let program: Program
    /// sRGB PNG bytes at the canvas size.
    public let png: Data
    /// The shader time uniform used for the frame.
    public let animationTime: Float
    /// The drawable size the frame was rendered at, before fitting it to the canvas.
    public let drawableWidth: Int
    public let drawableHeight: Int

    public init(program: Program, png: Data, animationTime: Float, drawableWidth: Int, drawableHeight: Int) {
        self.program = program
        self.png = png
        self.animationTime = animationTime
        self.drawableWidth = drawableWidth
        self.drawableHeight = drawableHeight
    }
}

/// A fixed-size output image; frames are aspect-fit onto black.
nonisolated public struct CaptureCanvas: Sendable, Equatable {
    /// The maximum number of pixels in a GPU readback, including after resizing.
    public static let maximumReadbackPixels = 16_777_216

    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        precondition(width > 0 && height > 0, "Capture canvas dimensions must be positive")
        self.width = width
        self.height = height
    }

    /// The aspect-fit rectangle for a frame, snapped to the full canvas when the padding is negligible.
    /// Returns an empty rectangle when either frame dimension is nonpositive.
    public func fittedRect(width frameWidth: Int, height frameHeight: Int) -> CGRect {
        guard frameWidth > 0, frameHeight > 0 else { return .zero }
        let scale = min(Double(width) / Double(frameWidth), Double(height) / Double(frameHeight))
        let fittedWidth = fittedDimension(frameWidth, scale: scale, limit: width)
        let fittedHeight = fittedDimension(frameHeight, scale: scale, limit: height)
        let horizontalPadding = width - fittedWidth
        let verticalPadding = height - fittedHeight
        // Avoid thin black lines around captures that nearly fill the canvas.
        if horizontalPadding <= 2, verticalPadding <= 2 - horizontalPadding {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }
        return CGRect(x: horizontalPadding / 2, y: verticalPadding / 2, width: fittedWidth, height: fittedHeight)
    }

    private func fittedDimension(_ dimension: Int, scale: Double, limit: Int) -> Int {
        let fitted = (Double(dimension) * scale).rounded()
        // Double(Int.max) rounds up, so clamp before converting back to Int.
        return fitted >= Double(limit) ? limit : max(1, Int(fitted))
    }

    static func boundedReadbackSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let limit = maximumReadbackPixels
        guard width > limit / height else { return (width, height) }

        // A side rounded up to one pixel still leaves the other side subject to the pixel limit.
        let scale = min(sqrt(Double(limit) / (Double(width) * Double(height))),
                        Double(limit) / Double(width), Double(limit) / Double(height))
        let boundedHeight = max(1, min(limit, Int(Double(height) * scale)))
        let boundedWidth = max(1, min(limit / boundedHeight, Int(Double(width) * scale)))
        return (boundedWidth, boundedHeight)
    }

    /// Encodes premultiplied BGRA8 sRGB pixels as a canvas-sized PNG.
    public func encodePNG(pixels: Data, width frameWidth: Int, height frameHeight: Int, bytesPerRow: Int,
                          contentRect: CGRect? = nil) throws -> Data {
        guard frameWidth > 0, frameHeight > 0, frameWidth <= Self.maximumReadbackPixels / frameHeight,
              bytesPerRow >= frameWidth * 4 else { throw FrameCaptureError.invalidPixels }
        let (inputBytes, inputOverflow) = bytesPerRow.multipliedReportingOverflow(by: frameHeight)
        let (outputStride, strideOverflow) = width.multipliedReportingOverflow(by: 4)
        let (_, outputOverflow) = outputStride.multipliedReportingOverflow(by: height)
        guard !inputOverflow, pixels.count == inputBytes, !strideOverflow, !outputOverflow,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: frameWidth, height: frameHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: outputStride,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw FrameCaptureError.invalidPixels
        }
        let rect = contentRect ?? fittedRect(width: frameWidth, height: frameHeight)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setBlendMode(.copy)
        context.interpolationQuality = rect.width == CGFloat(frameWidth) && rect.height == CGFloat(frameHeight) ? .none : .high
        context.draw(image, in: rect)
        guard let resized = context.makeImage() else { throw FrameCaptureError.encodingFailed }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw FrameCaptureError.encodingFailed
        }
        CGImageDestinationAddImage(destination, resized, nil)
        guard CGImageDestinationFinalize(destination) else { throw FrameCaptureError.encodingFailed }
        return data as Data
    }
}
