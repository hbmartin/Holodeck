import CoreGraphics
import Foundation
import ImageIO
import MetalKit
import XCTest
@_spi(Testing) @testable import MetalShaderRuntime

private struct SolidProgram: ShaderProgram {
    let id = "solid"
    let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct ShaderUniforms { float2 resolution; float time; float padding; };
        vertex float4 vertexShader(uint i [[vertex_id]]) {
            return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0, 1);
        }
        fragment float4 fragmentShader(constant ShaderUniforms& u [[buffer(0)]]) {
            return float4(1, 0, 0, 1);
        }
        """
    let sourceHash = "solid-v1"
    let label: String? = "Solid"
}

/// Main-actor flag for a capture task, so the test can stop feeding frames once it finishes.
@MainActor private final class Completion { var finished = false }

@MainActor
final class FrameCaptureTests: XCTestCase {
    private let red: [UInt8] = [255, 0, 0, 255]
    private let black: [UInt8] = [0, 0, 0, 255]

    func testCanvasFitsFramesAndSnapsNearFullFits() {
        let canvas = CaptureCanvas(width: 320, height: 180)
        XCTAssertEqual(canvas.fittedRect(width: 1920, height: 1080), CGRect(x: 0, y: 0, width: 320, height: 180))
        XCTAssertEqual(canvas.fittedRect(width: 400, height: 300), CGRect(x: 40, y: 0, width: 240, height: 180))
        XCTAssertEqual(canvas.fittedRect(width: 32, height: 10), CGRect(x: 0, y: 40, width: 320, height: 100))
        // One pixel short on each axis still fills the canvas.
        XCTAssertEqual(canvas.fittedRect(width: 319, height: 179), CGRect(x: 0, y: 0, width: 320, height: 180))
    }

    func testCanvasFittingHandlesNonpositiveAndExtremeDimensions() {
        let canvas = CaptureCanvas(width: 320, height: 180)
        XCTAssertEqual(canvas.fittedRect(width: 0, height: 0), .zero)
        XCTAssertEqual(canvas.fittedRect(width: -1, height: 3), .zero)
        XCTAssertEqual(canvas.fittedRect(width: 3, height: -1), .zero)

        let huge = CaptureCanvas(width: Int.max, height: Int.max)
        XCTAssertEqual(huge.fittedRect(width: 1, height: 1), CGRect(x: 0, y: 0, width: Int.max, height: Int.max))
        XCTAssertEqual(huge.fittedRect(width: 1, height: Int.max).width, 1)
    }

    func testCanvasRejectsInvalidBufferGeometry() {
        let canvas = CaptureCanvas(width: 1, height: 2)
        XCTAssertThrowsError(try canvas.encodePNG(pixels: Data(), width: 1, height: 2, bytesPerRow: Int.max)) {
            XCTAssertEqual($0 as? FrameCaptureError, .invalidPixels)
        }
        XCTAssertThrowsError(try canvas.encodePNG(pixels: Data(count: 4), width: 2, height: 1, bytesPerRow: 4)) {
            XCTAssertEqual($0 as? FrameCaptureError, .invalidPixels)
        }
        XCTAssertThrowsError(try canvas.encodePNG(pixels: Data(), width: 0, height: 2, bytesPerRow: 0)) {
            XCTAssertEqual($0 as? FrameCaptureError, .invalidPixels)
        }
        for output in [CaptureCanvas(width: Int.max, height: 1), CaptureCanvas(width: Int.max / 4, height: 2)] {
            XCTAssertThrowsError(try output.encodePNG(pixels: Data(count: 4), width: 1, height: 1, bytesPerRow: 4)) {
                XCTAssertEqual($0 as? FrameCaptureError, .invalidPixels)
            }
        }
    }

    func testCanvasAcceptsPaddedReadbackRows() throws {
        let canvas = CaptureCanvas(width: 1, height: 2)
        let row: [UInt8] = [0, 0, 255, 255, 0, 0, 0, 0]
        let png = try canvas.encodePNG(pixels: Data(row + row), width: 1, height: 2, bytesPerRow: row.count)
        let image = try decodedImage(png)
        XCTAssertEqual(try pixel(in: image, x: 0, y: 0), red)
        XCTAssertEqual(try pixel(in: image, x: 0, y: 1), red)
    }

    func testReadbackSizeRespectsPixelBudget() {
        let limit = CaptureCanvas.maximumReadbackPixels
        let exact = CaptureCanvas.boundedReadbackSize(width: 4096, height: 4096)
        XCTAssertEqual(exact.width, 4096)
        XCTAssertEqual(exact.height, 4096)
        XCTAssertEqual(exact.width * exact.height, limit)

        let large = CaptureCanvas.boundedReadbackSize(width: 6016, height: 3384)
        XCTAssertLessThan(large.width, 6016)
        XCTAssertLessThan(large.height, 3384)
        XCTAssertLessThanOrEqual(large.width * large.height, limit)
        XCTAssertEqual(Double(large.width) / Double(large.height), 6016.0 / 3384.0, accuracy: 0.001)

        let wide = CaptureCanvas.boundedReadbackSize(width: Int.max, height: 1)
        let tall = CaptureCanvas.boundedReadbackSize(width: 1, height: Int.max)
        XCTAssertEqual(wide.height, 1)
        XCTAssertEqual(tall.width, 1)
        XCTAssertTrue((1...limit).contains(wide.width))
        XCTAssertTrue((1...limit).contains(tall.height))
    }

    func testCanvasEncodesLetterboxedPNGAndRejectsMismatchedPixels() throws {
        let canvas = CaptureCanvas(width: 320, height: 180)
        let width = 40, height = 30
        var pixels = Data(count: width * height * 4)
        for offset in stride(from: 0, to: pixels.count, by: 4) { pixels[offset + 2] = 255; pixels[offset + 3] = 255 }
        let image = try decodedImage(canvas.encodePNG(pixels: pixels, width: width, height: height, bytesPerRow: width * 4))
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 180)
        XCTAssertEqual(try pixel(in: image, x: 160, y: 90), red)
        XCTAssertEqual(try pixel(in: image, x: 20, y: 90), black)
        XCTAssertThrowsError(try canvas.encodePNG(pixels: pixels.dropLast(), width: width, height: height,
                                                  bytesPerRow: width * 4)) {
            XCTAssertEqual($0 as? FrameCaptureError, .invalidPixels)
        }
    }

    func testRendererCapturesProgramFrameThroughGPUResize() async throws {
        let device = try metalDevice()
        let renderer = try makeRenderer(device: device, canvas: CaptureCanvas(width: 320, height: 180))
        let program = SolidProgram()
        let selected = try await renderer.select(program)
        XCTAssertTrue(selected)
        renderer.setActive(true)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try render(program, device: device, queue: queue, width: 400, height: 300)

        let frame = try await capture(renderer, source: source, queue: queue)

        XCTAssertEqual(frame.program.id, program.id)
        XCTAssertEqual(frame.animationTime, 1.5)
        XCTAssertEqual(frame.drawableWidth, 400)
        XCTAssertEqual(frame.drawableHeight, 300)
        let image = try decodedImage(frame.png)
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 180)
        XCTAssertEqual(try pixel(in: image, x: 160, y: 90), red)
        XCTAssertEqual(try pixel(in: image, x: 20, y: 90), black)
        XCTAssertEqual(try pixel(in: image, x: 300, y: 90), black)
    }

    func testRendererCapturesNativeCanvasAboveReadbackBudget() async throws {
        let device = try metalDevice()
        let canvas = CaptureCanvas(width: 6016, height: 3384)
        let renderer = try makeRenderer(device: device, canvas: canvas)
        let program = SolidProgram()
        _ = try await renderer.select(program)
        renderer.setActive(true)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try render(program, device: device, queue: queue, width: canvas.width, height: canvas.height)

        let frame = try await capture(renderer, source: source, queue: queue)
        XCTAssertEqual(frame.drawableWidth, canvas.width)
        XCTAssertEqual(frame.drawableHeight, canvas.height)
        let image = try decodedImage(frame.png)
        XCTAssertEqual(image.width, canvas.width)
        XCTAssertEqual(image.height, canvas.height)
        XCTAssertEqual(try pixel(in: image, x: image.width / 2, y: image.height / 2), red)
    }

    func testCaptureRequiresCanvasAndActiveProgram() async throws {
        let device = try metalDevice()
        let disabled = try makeRenderer(device: device, canvas: nil)
        _ = try await disabled.select(SolidProgram())
        disabled.setActive(true)
        await assertCaptureFails(disabled, with: .captureDisabled)
        XCTAssertEqual(disabled.scheduledCaptureResizePreparationCount, 0, "No canvas means no resize prewarm")

        let idle = try makeRenderer(device: device, canvas: CaptureCanvas(width: 64, height: 36))
        await assertCaptureFails(idle, with: .noActiveProgram)
        _ = try await idle.select(SolidProgram())
        await assertCaptureFails(idle, with: .noActiveProgram)
        XCTAssertEqual(idle.activeProgram?.id, "solid")
    }

    private func capture(_ renderer: ShaderRenderer<SolidProgram>, source: any MTLTexture,
                         queue: any MTLCommandQueue) async throws -> CapturedFrame<SolidProgram> {
        let completion = Completion()
        let request = Task { @MainActor in
            defer { completion.finished = true }
            return try await renderer.captureFrame()
        }
        defer { request.cancel() }
        for _ in 0..<2_000 where !completion.finished {
            await Task.yield()
            try present(source, to: renderer, queue: queue)
            try await Task.sleep(for: .milliseconds(5))
        }
        return try await request.value
    }

    /// Offers one drawable to a pending capture and waits for the GPU readback.
    private func present(_ source: any MTLTexture, to renderer: ShaderRenderer<SolidProgram>,
                         queue: any MTLCommandQueue) throws {
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        renderer.encodeCapture(from: source, animationTime: 1.5, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    private func assertCaptureFails(_ renderer: ShaderRenderer<SolidProgram>, with expected: FrameCaptureError,
                                    file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await renderer.captureFrame()
            XCTFail("Capture unexpectedly succeeded", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? FrameCaptureError, expected, file: file, line: line)
        }
    }

    private func makeRenderer(device: any MTLDevice, canvas: CaptureCanvas?) throws -> ShaderRenderer<SolidProgram> {
        let view = MTKView(frame: .zero, device: device)
        let compiler = ShaderCompiler(device: device, pixelFormat: CaptureResizer.pixelFormat)
        return try XCTUnwrap(ShaderRenderer<SolidProgram>(metalKitView: view, compiler: compiler, now: { 0 },
                                                          captureCanvas: canvas))
    }

    private func render(_ program: SolidProgram, device: any MTLDevice, queue: any MTLCommandQueue,
                        width: Int, height: Int) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CaptureResizer.pixelFormat,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let library = try device.makeLibrary(source: program.source, options: nil)
        let pipeline = try makeShaderPipeline(device: device, library: library, pixelFormat: CaptureResizer.pixelFormat)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        var uniforms = ShaderUniforms(resolution: SIMD2(Float(width), Float(height)), time: 0)
        encoder.setRenderPipelineState(pipeline.state)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        return texture
    }

    private func metalDevice() throws -> any MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is unavailable on this host") }
        return device
    }

    private func decodedImage(_ png: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func pixel(in image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setBlendMode(.copy)
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return rgba
    }
}
