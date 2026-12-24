import XCTest
import MetalShaderRuntime
#if os(macOS)
import Metal
#endif

final class ShaderUniformsAndClockTests: XCTestCase {
    func testEnvironmentLayout() {
        typealias Layout = MemoryLayout<ShaderEnvironmentUniforms>
        XCTAssertEqual(Layout.stride, 16)
        XCTAssertEqual(Layout.offset(of: \.daySeconds), 0)
        XCTAssertEqual(Layout.offset(of: \.yearFraction), 4)
        XCTAssertEqual(Layout.offset(of: \.sunAltitude), 8)
        XCTAssertEqual(Layout.offset(of: \.sunAzimuth), 12)
    }

    func testUniformLayout() {
        XCTAssertEqual(MemoryLayout<ShaderUniforms>.size, 16)
        XCTAssertEqual(MemoryLayout<ShaderUniforms>.stride, 16)
        XCTAssertEqual(MemoryLayout<ShaderUniforms>.offset(of: \.resolution), 0)
        XCTAssertEqual(MemoryLayout<ShaderUniforms>.offset(of: \.time), 8)
        XCTAssertEqual(MemoryLayout<ShaderUniforms>.offset(of: \.padding), 12)
    }

    func testInteractionLayoutAndRippleOrigin() {
        XCTAssertEqual(MemoryLayout<ShaderInteractionUniforms>.stride, 24)
        XCTAssertEqual(MemoryLayout<ShaderInteractionUniforms>.offset(of: \.position), 0)
        XCTAssertEqual(MemoryLayout<ShaderInteractionUniforms>.offset(of: \.rippleOrigin), 8)
        XCTAssertEqual(MemoryLayout<ShaderInteractionUniforms>.offset(of: \.rippleStartTime), 16)

        var interaction = ShaderInteractionUniforms()
        XCTAssertEqual(interaction.position, SIMD2(0.5, 0.5))
        XCTAssertLessThan(interaction.rippleStartTime, 0)
        interaction.move(by: SIMD2(2, -2))
        XCTAssertEqual(interaction.position, SIMD2(1, 0))
        interaction.triggerRipple(at: 2)
        interaction.move(by: SIMD2(-0.25, 0.25))
        XCTAssertEqual(interaction.position, SIMD2(0.75, 0.25))
        XCTAssertEqual(interaction.rippleOrigin, SIMD2(1, 0))
        XCTAssertEqual(interaction.rippleStartTime, 2)
    }

    #if os(macOS)
    func testOffscreenRendererBindsInteractionAndStillRendersLegacyShaders() throws {
        try XCTSkipUnless(MTLCreateSystemDefaultDevice() != nil, "Metal unavailable")
        let legacySource = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 vertexShader(uint id [[vertex_id]]) {
            const float2 corners[] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
            return float4(corners[id], 0, 1);
        }
        fragment float4 fragmentShader() { return float4(0, 0, 1, 1); }
        """
        let interactiveSource = legacySource + """

        struct ShaderInteractionUniforms {
            float2 position;
            float2 rippleOrigin;
            float rippleStartTime;
            float padding;
        };
        fragment float4 fragmentShaderWithInput(constant ShaderInteractionUniforms &input [[buffer(1)]]) {
            return float4(input.position.x, input.rippleOrigin.x, input.rippleStartTime, 1);
        }
        """
        let renderer = try OffscreenRenderer(context: MetalContext(source: interactiveSource),
                                             width: 2, height: 2, pixelFormat: .rgba32Float)
        func firstPixel(_ frame: RenderedFrame) -> SIMD4<Float> {
            frame.pixels.withUnsafeBytes { $0.loadUnaligned(as: SIMD4<Float>.self) }
        }
        XCTAssertEqual(firstPixel(try renderer.render(time: 1)), SIMD4(0.5, 0.5, -1, 1))

        var interaction = ShaderInteractionUniforms()
        interaction.move(by: SIMD2(0.25, 0))
        interaction.triggerRipple(at: 1)
        interaction.move(by: SIMD2(-0.5, 0))
        XCTAssertEqual(firstPixel(try renderer.render(time: 2, interaction: interaction)), SIMD4(0.25, 0.75, 1, 1))

        let environmentSource = interactiveSource + """

        fragment float4 fragmentShaderWithEnvironment(constant float4 &environment [[buffer(2)]]) {
            return environment;
        }
        """
        let live = try OffscreenRenderer(context: MetalContext(source: environmentSource),
                                         width: 2, height: 2, pixelFormat: .rgba32Float)
        XCTAssertEqual(firstPixel(try live.render(time: 0)), SIMD4(57600, 0.25, 0.39, 4.36))
        let night = ShaderEnvironmentUniforms(daySeconds: 30, yearFraction: 0.5, sunAltitude: -1, sunAzimuth: 2)
        XCTAssertEqual(firstPixel(try live.render(time: 1, environment: night)), SIMD4(30, 0.5, -1, 2))

        let legacyRenderer = try OffscreenRenderer(context: MetalContext(source: legacySource),
                                                   width: 2, height: 2, pixelFormat: .rgba32Float)
        XCTAssertEqual(firstPixel(try legacyRenderer.render(time: 1)), SIMD4(0, 0, 1, 1))
    }
    #endif

    func testClockExcludesInactiveTimeAndResets() {
        var clock = ShaderClock()
        clock.reset(at: 10, running: true)
        XCTAssertEqual(clock.elapsed(at: 12), 2)
        clock.setRunning(false, at: 13)
        clock.setRunning(false, at: 15)
        XCTAssertEqual(clock.elapsed(at: 100), 3)
        clock.setRunning(true, at: 100)
        clock.setRunning(true, at: 101)
        XCTAssertEqual(clock.elapsed(at: 102), 5)
        clock.reset(at: 103, running: false)
        XCTAssertEqual(clock.elapsed(at: 200), 0)
        clock.setRunning(true, at: 200)
        XCTAssertEqual(clock.elapsed(at: 201), 1)
    }
}
