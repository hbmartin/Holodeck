import Foundation
import Metal

nonisolated public enum ShaderCompilationError: LocalizedError {
    case missingFunction(String)
    case invalidUniformLayout
    case pipelineInterface(NSError)

    public static func isSourceDefect(_ error: Error) -> Bool {
        if error is ShaderCompilationError { return true }
        let native = error as NSError
        return native.domain == MTLLibraryErrorDomain && native.code == MTLLibraryError.compileFailure.rawValue
    }

    /// Wraps known vertex/fragment interface diagnostics as ``pipelineInterface(_:)``; other errors pass through.
    /// Driver error domains/codes vary by GPU. Only known interface diagnostics are source defects.
    public static func pipelineError(_ error: Error) -> Error {
        let native = error as NSError, diagnostic = native.localizedDescription.lowercased()
        if diagnostic.contains("output of type"), diagnostic.contains("not compatible with"), diagnostic.contains("color attachment") {
            return ShaderCompilationError.pipelineInterface(native)
        }
        if diagnostic.contains("fragment input"),
           diagnostic.contains("mismatching vertex shader output") || diagnostic.contains("not written by vertex shader") ||
           diagnostic.contains("not found in vertex shader output") {
            return ShaderCompilationError.pipelineInterface(native)
        }
        return error
    }

    public var errorDescription: String? {
        switch self {
        case .pipelineInterface(let error): return error.localizedDescription
        case .invalidUniformLayout: return "Uniforms must match the 16-byte buffer-0 contract"
        case .missingFunction(let name): return "The shader is missing its \(name) entry point."
        }
    }
}

public protocol ShaderCompiling: Sendable {
    func pipeline(for program: any ShaderProgram) async throws -> any MTLRenderPipelineState
}

/// Its actor executor keeps synchronous Metal compilation away from UIKit and drawing.
public actor ShaderCompiler: ShaderCompiling {
    private struct CacheKey: Hashable {
        let id: String
        let sourceHash: String
    }

    private let device: any MTLDevice
    private let pixelFormat: MTLPixelFormat
    private var pipelines: [CacheKey: any MTLRenderPipelineState] = [:]

    public init(device: any MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm_srgb) {
        self.device = device
        self.pixelFormat = pixelFormat
    }

    public func pipeline(for program: any ShaderProgram) throws -> any MTLRenderPipelineState {
        let cacheKey = CacheKey(id: program.id, sourceHash: program.sourceHash)
        if let cached = pipelines[cacheKey] { return cached }
        let library = try device.makeLibrary(source: program.source, options: nil)
        let pipeline = try makeShaderPipeline(device: device, library: library, pixelFormat: pixelFormat, label: program.label)
        pipelines[cacheKey] = pipeline
        return pipeline
    }
}

nonisolated public func makeShaderPipeline(device: any MTLDevice, library: any MTLLibrary,
                               pixelFormat: MTLPixelFormat, label: String? = nil) throws -> any MTLRenderPipelineState {
    guard let vertex = library.makeFunction(name: "vertexShader") else {
        throw ShaderCompilationError.missingFunction("vertexShader")
    }
    guard let fallbackFragment = library.makeFunction(name: "fragmentShader") else {
        throw ShaderCompilationError.missingFunction("fragmentShader")
    }
    let descriptor = MTLRenderPipelineDescriptor()
    if let label { descriptor.label = label }
    descriptor.vertexFunction = vertex
    descriptor.fragmentFunction = library.makeFunction(name: "fragmentShaderWithInput") ?? fallbackFragment
    descriptor.colorAttachments[0].pixelFormat = pixelFormat
    descriptor.rasterSampleCount = 1
    do { return try device.makeRenderPipelineState(descriptor: descriptor) }
    catch { throw ShaderCompilationError.pipelineError(error) }
}
