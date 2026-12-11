import XCTest
import MetalShaderRuntime

final class FramePacingTests: XCTestCase {
    func testTargetDividesDisplayRateEvenly() {
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 60), 30)
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 120), 30)
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 30), 30)
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 50), 25)
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 24), 24)
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 59.94), 29.97, accuracy: 0.001)
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 120, preferred: 60), 60)
    }

    func testInvalidRatesFallBackToThirty() {
        for rate in [0, -60, .nan, .infinity] {
            XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: rate), 30)
        }
        XCTAssertEqual(FramePacing.attainableTarget(displayFramesPerSecond: 60, preferred: 0), 30)
    }
}
