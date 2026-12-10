#if os(macOS)
import Foundation
import XCTest
import MetalShaderRuntime
@testable import HolodeckTooling

final class ShaderToolTests: XCTestCase {
    func testDimensionsAndTimeValidateBeforeGPUSetup() throws {
        for (width, height) in [(1, 1), (8192, 1), (1, 8192), (4096, 4096), (8192, 2048)] {
            try validateRenderDimensions(width: width, height: height)
        }
        for (width, height) in [(0, 1), (-1, 1), (8193, 1), (Int.max, 1), (Int.min, 1),
                                (1, 0), (1, -1), (1, 8193), (1, Int.max), (1, Int.min), (4097, 4096)] {
            XCTAssertThrowsError(try validateRenderDimensions(width: width, height: height))
        }
        for time: Float in [-1, .nan, .infinity, -.infinity] { XCTAssertThrowsError(try validateRenderTime(time)) }
        try validateRenderTime(0); try validateRenderTime(3.25); try ShaderUniforms.validateLayout()
        let options = [("--width", "0", "Invalid width"), ("--width", "8193", "Invalid width"),
                       ("--width", "text", "Invalid width"), ("--height", "0", "Invalid height")]
            + ["-1", "nan", "inf", "-inf", "true", "1e39"].map { ("--time", $0, "Invalid time") }
        for (option, value, diagnostic) in options {
            XCTAssertThrowsError(try ShaderTool.run(arguments: ["render", "/missing.metal", "/missing.png", option, value])) {
                XCTAssertEqual($0.localizedDescription, diagnostic)
            }
        }
    }
}
#endif
