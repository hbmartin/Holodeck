import CoreGraphics
import Foundation
import ImageIO
import Metal
import MetalPerformanceShaders
import XCTest
import zlib
@testable import HolodeckCore

@MainActor
final class RequestScreenshotTests: XCTestCase {
    private let black: [UInt8] = [0, 0, 0, 255]
    private let white: [UInt8] = [255, 255, 255, 255]

    func testLargeDrawableMetadataPreservesOriginalDimensionsAndBounds() throws {
        let fitted = RequestScreenshot.fittedRect(width: 10_240, height: 2880)
        XCTAssertEqual(fitted, CGRect(x: 0, y: 180, width: 1280, height: 360))
        let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: 1280 * 360 * 4),
                                               width: 1280, height: 360, bytesPerRow: 1280 * 4, contentRect: fitted)
        var context = ShaderRequestContext(shader: TestCatalog.initialShader, screenshot: png,
                                           animationTime: 1, width: 10_240, height: 2880)
        let restored = try JSONDecoder().decode(ShaderRequestContext.self, from: JSONEncoder().encode(context))
        XCTAssertEqual(restored.drawableWidth, 10_240)
        XCTAssertEqual(restored.drawableHeight, 2880)
        XCTAssertNoThrow(try restored.validate())
        try assertPlacement(decodedImage(png), rect: fitted)

        for (width, height, valid) in [(1, 1, true), (32_768, 32_768, true), (0, 1, false),
                                       (1, 0, false), (32_769, 1, false), (1, 32_769, false)] {
            context.drawableWidth = width
            context.drawableHeight = height
            if valid {
                XCTAssertNoThrow(try context.validate())
            } else {
                XCTAssertThrowsError(try context.validate(), "Accepted \(width) × \(height)")
            }
        }
    }

    func testScreenshotByteLimitRejectsDecodableOversizedPNG() throws {
        let png = try RequestScreenshot.encode(pixels: Data([255, 255, 255, 255]),
                                               width: 1, height: 1, bytesPerRow: 4)
        let atLimit = paddedPNG(png, byteCount: 4_000_000)
        let overLimit = paddedPNG(png, byteCount: 4_000_001)
        for (fixture, byteCount) in [(atLimit, 4_000_000), (overLimit, 4_000_001)] {
            XCTAssertEqual(fixture.count, byteCount)
            let image = try decodedImage(fixture)
            XCTAssertEqual(image.width, 1280)
            XCTAssertEqual(image.height, 720)
            XCTAssertEqual(try pixel(in: image, x: 640, y: 360), white)
        }
        var context = ShaderRequestContext(shader: TestCatalog.initialShader, screenshot: atLimit,
                                           animationTime: 1, width: 1, height: 1)
        XCTAssertNoThrow(try context.validate())
        context.screenshot = overLimit
        XCTAssertThrowsError(try context.validate())
    }

    func testEncodeFillsCanvasWhenFitIsOnePixelShort() throws {
        let canvas = CGRect(x: 0, y: 0, width: 1280, height: 720)
        for (width, height) in [(1000, 562), (1000, 563)] {
            XCTAssertEqual(RequestScreenshot.fittedRect(width: width, height: height), canvas)
            let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: width * height * 4),
                                                   width: width, height: height, bytesPerRow: width * 4)
            try assertPlacement(decodedImage(png), rect: canvas)
        }
    }

    func testEncodeFitsWideTallAndStandardScenesWithOpaquePadding() throws {
        for (width, height, rect) in [
            (32, 10, CGRect(x: 0, y: 160, width: 1280, height: 400)),
            (9, 16, CGRect(x: 437, y: 0, width: 405, height: 720)),
            (16, 9, CGRect(x: 0, y: 0, width: 1280, height: 720)),
            (1000, 560, CGRect(x: 0, y: 1, width: 1280, height: 717)),
        ] {
            let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: width * height * 4),
                                                   width: width, height: height, bytesPerRow: width * 4)
            try assertPlacement(decodedImage(png), rect: rect)
        }
    }

    func testOversizedMetalReadbackFitsAndFiltersFineDetail() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is unavailable on this host") }
        guard MPSSupportsMTLDevice(device) else { throw XCTSkip("Metal Performance Shaders is unavailable on this device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: 7680, height: 2400, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = source
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;

            vertex float4 captureVertex(uint i [[vertex_id]]) {
                return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0, 1);
            }

            fragment float4 captureFragment(float4 position [[position]]) {
                if (position.y >= 512 && position.y < 1024) {
                    float shade = uint(position.x) % 7 < 2 ? 1.0 : 0.0;
                    return float4(shade, shade, shade, 1);
                }
                if (position.y >= 1400 && position.y < 1900) {
                    return float4(0.5, 0.25, 0.125, 1);
                }
                return float4(1);
            }
            """, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = try XCTUnwrap(library.makeFunction(name: "captureVertex"))
        pipeline.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "captureFragment"))
        pipeline.colorAttachments[0].pixelFormat = descriptor.pixelFormat
        let pipelineState = try device.makeRenderPipelineState(descriptor: pipeline)
        let render = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
        render.setRenderPipelineState(pipelineState)
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()

        let rect = RequestScreenshot.fittedRect(width: source.width, height: source.height)
        XCTAssertEqual(rect, CGRect(x: 0, y: 160, width: 1280, height: 400))
        let readback = try XCTUnwrap(Renderer.snapshotTexture(source, contentRect: rect, commandBuffer: commandBuffer))
        XCTAssertEqual(readback.width, 1280)
        XCTAssertEqual(readback.height, 400)
        let stride = readback.width * 4
        let buffer = try XCTUnwrap(device.makeBuffer(length: stride * readback.height, options: .storageModeShared))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: readback, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: readback.width, height: readback.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: stride,
                  destinationBytesPerImage: buffer.length)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed, String(describing: commandBuffer.error))
        let png = try RequestScreenshot.encode(pixels: Data(bytes: buffer.contents(), count: buffer.length),
                                               width: readback.width, height: readback.height,
                                               bytesPerRow: stride, contentRect: rect)
        let image = try decodedImage(png)
        try assertPlacement(image, rect: rect)

        let sceneTop = image.height - Int(rect.maxY)
        let stripeValues = try (500..<514).map { x in
            try pixel(in: image, x: x, y: sceneTop + 128)[0]
        }
        XCTAssertTrue(stripeValues.allSatisfy { (120...175).contains($0) },
                      "Fine stripes should filter to intermediate gray: \(stripeValues)")
        let brightest = try XCTUnwrap(stripeValues.max())
        let darkest = try XCTUnwrap(stripeValues.min())
        XCTAssertLessThanOrEqual(brightest - darkest, 12, "Fine stripes should not alias")
        let patch = try pixel(in: image, x: 640, y: sceneTop + 256)
        for (sample, expected) in zip(patch, [188, 137, 99, 255]) {
            XCTAssertEqual(Double(sample), Double(expected), accuracy: 3)
        }
    }

    private func paddedPNG(_ png: Data, byteCount: Int) -> Data {
        // Include a valid ancillary chunk immediately before IEND.
        let payloadSize = byteCount - png.count - 12
        let keyword = Data("Padding\0".utf8)
        var chunk = Data("tEXt".utf8)
        chunk.append(keyword)
        chunk.append(Data(repeating: 65, count: payloadSize - keyword.count))
        let checksum = chunk.withUnsafeBytes { bytes in
            crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count))
        }

        var padded = Data(png.dropLast(12))
        var length = UInt32(payloadSize).bigEndian
        var crc = UInt32(checksum).bigEndian
        withUnsafeBytes(of: &length) { padded.append(contentsOf: $0) }
        padded.append(chunk)
        withUnsafeBytes(of: &crc) { padded.append(contentsOf: $0) }
        padded.append(png.suffix(12))
        return padded
    }

    private func decodedImage(_ png: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func assertPlacement(_ image: CGImage, rect: CGRect) throws {
        XCTAssertEqual(image.width, 1280)
        XCTAssertEqual(image.height, 720)
        let minX = Int(rect.minX), maxX = Int(rect.maxX), midX = Int(rect.midX)
        let minY = image.height - Int(rect.maxY), maxY = image.height - Int(rect.minY)
        let midY = (minY + maxY) / 2
        for (x, y) in [(minX, midY), (maxX - 1, midY), (midX, minY), (midX, maxY - 1)] {
            XCTAssertEqual(try pixel(in: image, x: x, y: y), white, "Scene at (\(x), \(y))")
        }
        for (x, y) in [(minX - 1, midY), (maxX, midY), (midX, minY - 1), (midX, maxY)]
            where (0..<1280).contains(x) && (0..<720).contains(y) {
            XCTAssertEqual(try pixel(in: image, x: x, y: y), black, "Padding at (\(x), \(y))")
        }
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
