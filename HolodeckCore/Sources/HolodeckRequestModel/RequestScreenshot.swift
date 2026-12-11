import CoreGraphics
import Foundation
import Metal
import MetalShaderRuntime
import HolodeckCatalog

/// Request screenshots use a fixed 1280×720 canvas and request-specific error wording.
nonisolated package enum RequestScreenshot {
    package static let canvas = CaptureCanvas(width: 1280, height: 720)
    package static var canvasWidth: Int { canvas.width }
    package static var canvasHeight: Int { canvas.height }
    package static let maximumReadbackPixels = CaptureCanvas.maximumReadbackPixels

    package static func fittedRect(width: Int, height: Int) -> CGRect {
        canvas.fittedRect(width: width, height: height)
    }

    package static func encode(pixels: Data, width: Int, height: Int, bytesPerRow: Int, contentRect: CGRect? = nil) throws -> Data {
        try ShaderRequestError.mappingCapture {
            try canvas.encodePNG(pixels: pixels, width: width, height: height, bytesPerRow: bytesPerRow,
                                 contentRect: contentRect)
        }
    }
}

/// The capture resizer with request error wording.
nonisolated package enum RequestScreenshotResizer {
    package static let pixelFormat = CaptureResizer.pixelFormat

    package static func makePipeline(device: any MTLDevice) async throws -> any MTLRenderPipelineState {
        do { return try await CaptureResizer.makePipeline(device: device) }
        catch let error as FrameCaptureError { throw ShaderRequestError(capture: error) }
    }

    package static func encode(_ source: any MTLTexture, contentRect: CGRect, pipeline: any MTLRenderPipelineState,
                       commandBuffer: any MTLCommandBuffer,
                       makeEncoder: (any MTLCommandBuffer, MTLRenderPassDescriptor) -> (any MTLRenderCommandEncoder)? = {
                           $0.makeRenderCommandEncoder(descriptor: $1)
                       }) throws -> any MTLTexture {
        try ShaderRequestError.mappingCapture {
            try CaptureResizer.encode(source, contentRect: contentRect, pipeline: pipeline,
                                      commandBuffer: commandBuffer, makeEncoder: makeEncoder)
        }
    }
}

extension ShaderRequestError {
    /// Request wording for frame-capture failures.
    init(capture error: FrameCaptureError) {
        switch error {
        case .noActiveProgram: self = .unavailable("A playing shader is required to capture context.")
        case .busy: self = .unavailable("Another scene capture is finishing. Try again.")
        case .paused: self = .unavailable("Resume the viewer and try capturing again.")
        case .timedOut: self = .unavailable("Couldn’t capture the playing shader. Try again.")
        case .programChanged: self = .unavailable("The scene changed while capturing it. Try again.")
        case .unsupportedPixelFormat: self = .unavailable("The scene capture uses an unsupported pixel format.")
        case .resizePreparationFailed: self = .unavailable("Couldn’t prepare resizing for this scene capture.")
        case .resizePreparationTimedOut: self = .unavailable("Scene capture timed out while waiting for resize setup. Try again.")
        case .resizeRecoveryExhausted: self = .unavailable("Scene capture resize setup is stalled. Quit and reopen Holodeck.")
        case .allocationFailed: self = .unavailable("Unable to allocate frame capture.")
        case .frameCaptureFailed: self = .unavailable("Frame capture failed.")
        case .invalidPixels, .captureDisabled: self = .unavailable("Unable to capture screenshot.")
        case .encodingFailed: self = .invalidRequest
        }
    }

    static func mappingCapture<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as FrameCaptureError { throw ShaderRequestError(capture: error) }
    }
}

extension ShaderRenderer where Program == ShaderDefinition {
    /// Captures the playing scene as request context: a 1280×720 screenshot plus the shader's source and metadata.
    public func captureSnapshot() async throws -> ShaderRequestContext {
        try Task.checkCancellation()
        guard let captureCanvas else { throw ShaderRequestError(capture: .captureDisabled) }
        guard captureCanvas == RequestScreenshot.canvas else {
            throw ShaderRequestError.unavailable("Request screenshots require a 1280×720 capture canvas.")
        }
        let frame: CapturedFrame<ShaderDefinition>
        do { frame = try await captureFrame() }
        catch let error as FrameCaptureError { throw ShaderRequestError(capture: error) }
        return ShaderRequestContext(shader: frame.program, screenshot: frame.png, animationTime: frame.animationTime,
                                    width: frame.drawableWidth, height: frame.drawableHeight)
    }
}
