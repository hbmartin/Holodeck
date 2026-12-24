import Foundation
import Metal
import XCTest
import MetalShaderRuntime

private struct CacheTestProgram: ShaderProgram {
    let id: String
    let sourceHash: String
    let fragmentRed: Int

    var source: String {
        """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 vertexShader() { return float4(0, 0, 0, 1); }
        fragment float4 fragmentShader() { return float4(\(fragmentRed), 0, 0, 1); }
        """
    }
}

final class ShaderCompilerTests: XCTestCase {
    @MainActor
    func testPipelineCacheKeepsProgramIDAndSourceHashDistinct() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let compiler = ShaderCompiler(device: device)
        let first = CacheTestProgram(id: "scene", sourceHash: "sha256:a", fragmentRed: 1)
        let second = CacheTestProgram(id: "scene:sha256", sourceHash: "a", fragmentRed: 0)

        let firstPipeline = try await compiler.pipeline(for: first)
        let secondPipeline = try await compiler.pipeline(for: second)
        let cachedPipeline = try await compiler.pipeline(for: first)
        XCTAssertFalse(firstPipeline.state === secondPipeline.state)
        XCTAssertTrue(firstPipeline.state === cachedPipeline.state)
    }

    func testActualPipelineInterfaceMismatchIsASourceDefect() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 color [[user(color)]]; };
        struct FragmentIn { float4 position [[position]]; float3 color [[user(color)]]; };
        vertex VertexOut vertexShader(uint id [[vertex_id]]) { VertexOut o; o.position=float4(0,0,0,1); o.color=float2(float(id),0); return o; }
        fragment float4 fragmentShader(FragmentIn in [[stage_in]]) { return float4(in.color,1); }
        """
        let library = try device.makeLibrary(source:source,options:nil)
        XCTAssertThrowsError(try makeShaderPipeline(device:device,library:library,pixelFormat:.bgra8Unorm_srgb)) { error in
            guard case ShaderCompilationError.pipelineInterface(let underlying) = error else { return XCTFail("Pipeline mismatch lost source classification: \(error)") }
            XCTAssertTrue(ShaderCompilationError.isSourceDefect(error))
            XCTAssertTrue(underlying.localizedDescription.lowercased().contains("fragment input"))
        }
    }
    func testActualFragmentOutputMismatchIsASourceDefect() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 vertexShader(uint id [[vertex_id]]) { return float4(0,0,0,1); }
        fragment uint4 fragmentShader() { return uint4(1); }
        """
        let library = try device.makeLibrary(source:source,options:nil)
        XCTAssertThrowsError(try makeShaderPipeline(device:device,library:library,pixelFormat:.bgra8Unorm_srgb)) {
            XCTAssertTrue(ShaderCompilationError.isSourceDefect($0));XCTAssertTrue($0.localizedDescription.contains("color attachment"))
        }
    }
    private func pipeline(_ entryPoints: String) throws -> ShaderPipeline {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = try device.makeLibrary(source: "#include <metal_stdlib>\nusing namespace metal;\n" + entryPoints, options: nil)
        return try makeShaderPipeline(device: device, library: library, pixelFormat: .bgra8Unorm_srgb)
    }

    func testPipelineReportsWhetherTheProgramReadsInput() throws {
        let legacy = """
        vertex float4 vertexShader() { return float4(0, 0, 0, 1); }
        fragment float4 fragmentShader() { return 1; }

        """
        XCTAssertFalse(try pipeline(legacy).acceptsInteraction)
        let input = "fragment float4 fragmentShaderWithInput() { return 1; }"
        let environment = "fragment float4 fragmentShaderWithEnvironment() { return 1; }"
        XCTAssertTrue(try pipeline(legacy + input).acceptsInteraction)
        XCTAssertFalse(try pipeline(legacy + input).readsEnvironment)
        for source in [legacy + environment, legacy + input + environment] {
            let result = try pipeline(source)
            XCTAssertTrue(result.readsEnvironment)
            XCTAssertTrue(result.acceptsInteraction)
        }
    }

    /// Metal aborts the process instead of throwing when a pipeline uses an unspecialized function.
    func testFunctionConstantsInEntryPointsAreSourceDefects() throws {
        let required = "constant bool flag [[function_constant(0)]];\n"
        let optional = required + "constant bool enabled = is_function_constant_defined(flag) ? flag : false;\n"
        let vertex = "vertex float4 vertexShader() { return float4(0, 0, 0, 1); }\n"
        let fragment = "fragment float4 fragmentShader() { return 1; }\n"
        let sources = [
            ("fragmentShaderWithEnvironment", required + vertex + fragment + "fragment float4 fragmentShaderWithEnvironment() { return flag ? 1 : 0; }"),
            ("fragmentShaderWithInput", required + vertex + fragment + "fragment float4 fragmentShaderWithInput() { return flag ? 1 : 0; }"),
            ("fragmentShaderWithInput", optional + vertex + fragment + "fragment float4 fragmentShaderWithInput() { return enabled ? 1 : 0; }"),
            ("fragmentShader", required + vertex + "fragment float4 fragmentShader() { return flag ? 1 : 0; }"),
            ("vertexShader", required + "vertex float4 vertexShader() { return float4(0, 0, 0, flag ? 1 : 2); }\n" + fragment)
        ]
        for (name, source) in sources {
            XCTAssertThrowsError(try pipeline(source), name) { error in
                guard case ShaderCompilationError.unusableFunction(name, _) = error else { return XCTFail("Unexpected error: \(error)") }
                XCTAssertTrue(ShaderCompilationError.isSourceDefect(error))
                XCTAssertTrue(error.localizedDescription.contains("flag"), error.localizedDescription)
            }
        }
        // An unused constant doesn't affect the entry points.
        XCTAssertNoThrow(try pipeline(required + vertex + fragment))
    }

    func testEntryPointWithTheWrongFunctionTypeIsASourceDefect() throws {
        let vertex = "vertex float4 vertexShader() { return float4(0, 0, 0, 1); }\n"
        let fragment = "fragment float4 fragmentShader() { return 1; }\n"
        for (name, source) in [
            ("fragmentShaderWithEnvironment", vertex + fragment + "vertex float4 fragmentShaderWithEnvironment() { return 0; }"),
            ("fragmentShaderWithInput", vertex + fragment + "vertex float4 fragmentShaderWithInput() { return 0; }"),
            ("fragmentShader", vertex + "kernel void fragmentShader() {}"),
            ("vertexShader", "fragment float4 vertexShader() { return 1; }\n" + fragment)
        ] {
            XCTAssertThrowsError(try pipeline(source), name) { error in
                guard case ShaderCompilationError.unusableFunction(name, _) = error else { return XCTFail("Unexpected error: \(error)") }
                XCTAssertTrue(ShaderCompilationError.isSourceDefect(error))
            }
        }
    }

    func testPipelineClassifierPreservesDiagnosticsAndDoesNotClassifyVendorCodesAlone() {
        for diagnostic in ["Fragment input(s) `user(color)` mismatching vertex shader output type(s) or not written by vertex shader",
                           "Link failed: fragment input vPos was not found in vertex shader outputs"] {
            let original = NSError(domain:"AGXMetalTest",code:3,userInfo:[NSLocalizedDescriptionKey:diagnostic])
            let classified = ShaderCompilationError.pipelineError(original)
            guard case ShaderCompilationError.pipelineInterface(let underlying) = classified else { return XCTFail("Known interface defect was not wrapped") }
            XCTAssertEqual(underlying,original); XCTAssertEqual(classified.localizedDescription,diagnostic)
        }
        for diagnostic in ["Out of memory", "Internal compiler error", "Unsupported resource", "Unknown renderer failure"] {
            let original = NSError(domain:"AGXMetalTest",code:3,userInfo:[NSLocalizedDescriptionKey:diagnostic])
            let classified = ShaderCompilationError.pipelineError(original)
            XCTAssertFalse(ShaderCompilationError.isSourceDefect(classified)); XCTAssertEqual(classified as NSError,original)
        }
    }
}
