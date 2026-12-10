#if os(macOS)
import Foundation
import XCTest
@testable import MetalShaderRuntimeCLI

final class RegressionProbeTests: XCTestCase {
    func testProbeRejectsMalformedSamplesAndPreservesSignedUnderflow() throws {
        for payload in ["{}", "null", "[-1]", "[true]", "[false]", "[\"3\"]", "[null]", "[[0]]", "[1e39]"] {
            XCTAssertThrowsError(try RegressionProbe.renderSamples(JSONSerialization.jsonObject(with: Data(payload.utf8), options: [.fragmentsAllowed])), payload)
        }
        for payload in ["{}", "null", "[]", "[null]", "[[0]]", "[[0,1,2]]", "[[true,1]]", "[[0,\"1\"]]", "[[1e39,0]]"] {
            XCTAssertThrowsError(try RegressionProbe.computeSamples(JSONSerialization.jsonObject(with: Data(payload.utf8), options: [.fragmentsAllowed])), payload)
        }
        let input = try JSONSerialization.jsonObject(with: Data("[-0.0,-1e-100,1e-100,3.25]".utf8))
        let times = try RegressionProbe.renderSamples(input)
        XCTAssertEqual(times.map(\.bitPattern), [0x80000000, 0x80000000, 0, Float(3.25).bitPattern])
        XCTAssertEqual(try RegressionProbe.renderSamples([]), [])
    }
    func testUsageNamesTheCallingTool() {
        XCTAssertThrowsError(try RegressionProbe.run(arguments: [], toolName: "example-tool")) {
            XCTAssertEqual($0.localizedDescription,
                           "Usage: example-tool probe compute|render source.metal samples.json result.json")
        }
    }
}
#endif
