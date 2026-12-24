/// A complete Metal source library for a fullscreen fragment shader.
///
/// The source must define `vertexShader` (covering the viewport with three vertices
/// generated from `vertex_id`) and `fragmentShader`, which reads ``ShaderUniforms``
/// from fragment buffer 0. An optional `fragmentShaderWithInput` uses the same
/// buffer 0 and reads ``ShaderInteractionUniforms`` from fragment buffer 1.
/// When present, `fragmentShaderWithEnvironment` takes precedence over both,
/// uses the same two buffers and reads ``ShaderEnvironmentUniforms`` from buffer 2.
/// Entry points can't use
/// Metal function constants, because the runtime doesn't specialize them.
public protocol ShaderProgram: Sendable {
    /// Stable identity, combined with ``sourceHash`` to cache compiled pipelines.
    var id: String { get }
    /// The complete Metal source library.
    var source: String { get }
    /// A hash of ``source``; a change invalidates cached pipelines.
    var sourceHash: String { get }
    /// An optional debug label for pipelines and render encoders.
    var label: String? { get }
}

extension ShaderProgram {
    public var label: String? { nil }
}
