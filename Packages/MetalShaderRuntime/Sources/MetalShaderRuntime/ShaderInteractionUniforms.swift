import Metal
import simd

/// Fragment buffer 1 for `fragmentShaderWithInput`. Coordinates run from zero at
/// the top left to one at the bottom right. A negative ripple start means idle.
nonisolated public struct ShaderInteractionUniforms: Sendable {
    public private(set) var position = SIMD2<Float>(repeating: 0.5)
    public private(set) var rippleOrigin = SIMD2<Float>(repeating: 0.5)
    public private(set) var rippleStartTime: Float = -1
    private var padding: Float = 0

    public init() {}

    public mutating func move(by delta: SIMD2<Float>) {
        position = simd_clamp(position + delta, .zero, SIMD2(repeating: 1))
    }

    public mutating func triggerRipple(at time: Float) {
        rippleOrigin = position
        rippleStartTime = time
    }

    public func bind(to encoder: any MTLRenderCommandEncoder) {
        var uniforms = self
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Self>.stride, index: 1)
    }
}
