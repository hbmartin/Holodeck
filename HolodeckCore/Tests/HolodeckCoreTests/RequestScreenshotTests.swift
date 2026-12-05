import CoreGraphics
import Foundation
import ImageIO
import Metal
import XCTest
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
        try assertPlacement(png, rect: fitted)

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
        context = restored
        context.screenshot = Data(repeating: 0, count: 4_000_001)
        XCTAssertThrowsError(try context.validate())
    }

    func testEncodeFitsWideTallAndStandardScenesWithOpaquePadding() throws {
        for (width, height, rect) in [
            (32, 10, CGRect(x: 0, y: 160, width: 1280, height: 400)),
            (9, 16, CGRect(x: 437, y: 0, width: 405, height: 720)),
            (16, 9, CGRect(x: 0, y: 0, width: 1280, height: 720)),
        ] {
            let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: width * height * 4),
                                                   width: width, height: height, bytesPerRow: width * 4)
            try assertPlacement(png, rect: rect)
        }
    }

    func testOversizedMetalReadbackFitsBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is unavailable on this host") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: 7680, height: 2400, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = source
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 1, 1, 1)
        let render = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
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
        try assertPlacement(png, rect: rect)
    }

    private func assertPlacement(_ png: Data, rect: CGRect) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1280)
        XCTAssertEqual(image.height, 720)
        let minX = Int(rect.minX), maxX = Int(rect.maxX), midX = Int(rect.midX)
        let minY = Int(rect.minY), maxY = Int(rect.maxY), midY = Int(rect.midY)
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
