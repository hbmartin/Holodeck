import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import HolodeckRequestModel
import HolodeckTestSupport

@MainActor
final class RequestPhotoTests: XCTestCase {
    func testEncodingTurnsThePictureUprightShrinksItAndDropsItsMetadata() throws {
        // Red fills the stored picture's left half, which orientation 6 displays at the top.
        let sideways = try jpeg(width: 2400, height: 1200, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.85, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "private"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test Phone"]
        ]) { context in
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
        }
        XCTAssertNotNil(try properties(of: sideways)[kCGImagePropertyGPSDictionary], "The fixture carries a location")

        let photo = try RequestPhoto.encode(sideways)
        XCTAssertNoThrow(try RequestPhoto.validate(photo))
        let encoded = try properties(of: photo)
        XCTAssertEqual(encoded[kCGImagePropertyPixelWidth] as? Int, 768)
        XCTAssertEqual(encoded[kCGImagePropertyPixelHeight] as? Int, 1536)
        XCTAssertNil(encoded[kCGImagePropertyGPSDictionary])
        XCTAssertEqual(encoded[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        XCTAssertNil((encoded[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment])
        XCTAssertNil((encoded[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel])
        let (top, bottom) = try redness(of: photo)
        XCTAssertGreaterThan(top, 200)
        XCTAssertLessThan(bottom, 60)
    }

    func testEncodingFitsTheSizeLimitAndNeverEnlarges() throws {
        let noisy = try jpeg(width: 1536, height: 1536, properties: [:]) { context in
            arc4random_buf(context.data!, context.bytesPerRow * context.height)
        }
        XCTAssertGreaterThan(noisy.count, RequestPhoto.maximumBytes, "The fixture needs a lower quality")
        let photo = try RequestPhoto.encode(noisy)
        XCTAssertLessThanOrEqual(photo.count, RequestPhoto.maximumBytes)

        let small = try properties(of: RequestPhoto.encode(jpeg(width: 320, height: 200, properties: [:]) { _ in }))
        XCTAssertEqual(small[kCGImagePropertyPixelWidth] as? Int, 320)
        XCTAssertEqual(small[kCGImagePropertyPixelHeight] as? Int, 200)
        XCTAssertThrowsError(try RequestPhoto.encode(Data("not a picture".utf8)))
    }

    func testOnlyManualCreativeRequestsAcceptAValidPhoto() throws {
        let png = try RequestScreenshot.encode(pixels: Data([128, 64, 32, 255]), width: 1, height: 1, bytesPerRow: 4)
        let context = ShaderRequestContext(shader: TestCatalog.initialShader, screenshot: png, animationTime: 0, width: 1920, height: 1080)
        let photo = try RequestPhoto.encode(png)
        var request = ShaderRequest(prompt: "Like this drawing", context: context, photo: photo)
        XCTAssertNoThrow(try request.validate())
        XCTAssertEqual(try JSONDecoder().decode(ShaderRequest.self, from: JSONEncoder().encode(request)), request)

        request.photo = png
        XCTAssertThrowsError(try request.validate(), "The Mac stores only JPEG photos")
        request.photo = photo + Data(count: RequestPhoto.maximumBytes)
        XCTAssertThrowsError(try request.validate())
        request.photo = photo; request.origin = .automatic
        XCTAssertThrowsError(try request.validate())

        // Requests saved before photos existed have no such key.
        request.origin = .manual; request.photo = nil
        let saved = try JSONEncoder().encode(request)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("\"photo\""))
        XCTAssertNil(try JSONDecoder().decode(ShaderRequest.self, from: saved).photo)
    }

    func testLargestRequestFitsInOneMessage() {
        // Payloads are JSON, so images grow by a third in base64 and "/" is escaped.
        let images = Double(4_000_000 + RequestPhoto.maximumBytes) * 4 / 3 * (1 + 1 / 64)
        XCTAssertLessThan(images + Double(1 << 20) * 1.25, 8 * 1024 * 1024)
    }

    private func jpeg(width: Int, height: Int, properties: [CFString: Any], draw: (CGContext) -> Void) throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        draw(context)
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func properties(of image: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(image as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    /// The red value near the top and bottom of the picture as displayed.
    private func redness(of image: Data) throws -> (top: UInt8, bottom: UInt8) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(image as CFData, nil))
        let picture = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 4, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: 1, height: 4))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        // Bitmap memory starts with the top row.
        return (bytes[0], bytes[12])
    }
}
