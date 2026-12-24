import Foundation
import Metal

nonisolated public enum ShaderCompilationError: LocalizedError {
    case missingFunction(String)
    /// The entry point exists, but Metal can't use it in a pipeline as written.
    case unusableFunction(String, reason: String)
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
        case .unusableFunction(let name, let reason): return "The shader’s \(name) entry point \(reason)."
        }
    }
}

/// A compiled program and which of its optional features the pipeline uses.
nonisolated public struct ShaderPipeline: Sendable {
    public let state: any MTLRenderPipelineState
    public let readsEnvironment: Bool
    public let acceptsInteraction: Bool

    public init(state: any MTLRenderPipelineState, acceptsInteraction: Bool, readsEnvironment: Bool = false) {
        self.state = state
        self.acceptsInteraction = acceptsInteraction || readsEnvironment
        self.readsEnvironment = readsEnvironment
    }
}

public protocol ShaderCompiling: Sendable {
    func pipeline(for program: any ShaderProgram) async throws -> ShaderPipeline
}

/// Its actor executor keeps synchronous Metal compilation away from UIKit and drawing.
public actor ShaderCompiler: ShaderCompiling {
    private struct CacheKey: Hashable {
        let id: String
        let sourceHash: String
    }

    private let device: any MTLDevice
    private let pixelFormat: MTLPixelFormat
    private var pipelines: [CacheKey: ShaderPipeline] = [:]

    public init(device: any MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm_srgb) {
        self.device = device
        self.pixelFormat = pixelFormat
    }

    public func pipeline(for program: any ShaderProgram) throws -> ShaderPipeline {
        let cacheKey = CacheKey(id: program.id, sourceHash: program.sourceHash)
        if let cached = pipelines[cacheKey] { return cached }
        let library = try device.makeLibrary(source: program.source, options: nil)
        let pipeline = try makeShaderPipeline(device: device, library: library, pixelFormat: pixelFormat, label: program.label)
        pipelines[cacheKey] = pipeline
        return pipeline
    }
}

nonisolated public func makeShaderPipeline(device: any MTLDevice, library: any MTLLibrary,
                               pixelFormat: MTLPixelFormat, label: String? = nil) throws -> ShaderPipeline {
    guard let vertex = try entryPoint("vertexShader", type: .vertex, in: library) else {
        throw ShaderCompilationError.missingFunction("vertexShader")
    }
    guard let fallbackFragment = try entryPoint("fragmentShader", type: .fragment, in: library) else {
        throw ShaderCompilationError.missingFunction("fragmentShader")
    }
    let interactiveFragment = try entryPoint("fragmentShaderWithInput", type: .fragment, in: library)
    let environmentFragment = try entryPoint("fragmentShaderWithEnvironment", type: .fragment, in: library)
    let descriptor = MTLRenderPipelineDescriptor()
    if let label { descriptor.label = label }
    descriptor.vertexFunction = vertex
    descriptor.fragmentFunction = environmentFragment ?? interactiveFragment ?? fallbackFragment
    descriptor.colorAttachments[0].pixelFormat = pixelFormat
    descriptor.rasterSampleCount = 1
    do {
        return ShaderPipeline(state: try device.makeRenderPipelineState(descriptor: descriptor),
                              acceptsInteraction: interactiveFragment != nil, readsEnvironment: environmentFragment != nil)
    } catch { throw ShaderCompilationError.pipelineError(error) }
}

/// Metal aborts the process when a pipeline uses an unspecialized function, even if every
/// constant is optional, and reports a wrong function type as a compiler connection failure.
nonisolated private func entryPoint(_ name: String, type: MTLFunctionType, in library: any MTLLibrary) throws -> (any MTLFunction)? {
    guard let function = library.makeFunction(name: name) else { return nil }
    guard function.functionType == type else {
        throw ShaderCompilationError.unusableFunction(name, reason: "must be a \(type == .vertex ? "vertex" : "fragment") function")
    }
    guard function.functionConstantsDictionary.isEmpty else {
        let constants = function.functionConstantsDictionary.keys.sorted().joined(separator: ", ")
        throw ShaderCompilationError.unusableFunction(name, reason: "uses unsupported function constants: \(constants)")
    }
    return function
}
