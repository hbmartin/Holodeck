import CoreGraphics
import Metal

nonisolated enum RequestScreenshotResizer {
    static let preparationFailed = ShaderRequestError.unavailable("Couldn’t prepare resizing for this scene capture.")
    static let allocationFailed = ShaderRequestError.unavailable("Unable to allocate frame capture.")
    static let preparationTimedOut = ShaderRequestError.unavailable("Scene capture timed out while waiting for resize setup. Try again.")
    static let recoveryExhausted = ShaderRequestError.unavailable("Scene capture resize setup is stalled. Quit and reopen Holodeck.")
    static let frameCaptureFailed = ShaderRequestError.unavailable("Frame capture failed.")
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm_srgb

    static func makePipeline(device: any MTLDevice) async throws -> any MTLRenderPipelineState {
        let library = try await device.makeLibrary(source: shaderSource, options: nil)
        guard let vertex = library.makeFunction(name: "captureVertex"),
              let fragment = library.makeFunction(name: "resizeFragment") else { throw preparationFailed }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Downsample Shader Capture"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        return try await device.makeRenderPipelineState(descriptor: descriptor)
    }

    static func encode(_ source: any MTLTexture, contentRect: CGRect, pipeline: any MTLRenderPipelineState,
                       commandBuffer: any MTLCommandBuffer,
                       makeEncoder: (any MTLCommandBuffer, MTLRenderPassDescriptor) -> (any MTLRenderCommandEncoder)? = {
                           $0.makeRenderCommandEncoder(descriptor: $1)
                       }) throws -> any MTLTexture {
        let width = Int(contentRect.width), height = Int(contentRect.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        guard let destination = source.device.makeTexture(descriptor: descriptor) else { throw allocationFailed }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = makeEncoder(commandBuffer, pass) else { throw frameCaptureFailed }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        var destinationSize = SIMD2(Float(width), Float(height))
        encoder.setFragmentBytes(&destinationSize, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return destination
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        vertex float4 captureVertex(uint index [[vertex_id]]) {
            return float4(index == 1 ? 3.0 : -1.0, index == 2 ? 3.0 : -1.0, 0, 1);
        }

        // A linear sample at the weighted position combines two adjacent tent taps.
        float2 pairedTap(int index, float center, float radius) {
            const float position = float(index) + 0.5;
            const float left = max(0.0f, radius - abs(position - center));
            const float right = max(0.0f, radius - abs(position + 1.0f - center));
            const float weight = left + right;
            return float2(position + right / max(weight, 1e-8f), weight);
        }

        fragment float4 resizeFragment(float4 position [[position]], texture2d<float> source [[texture(0)]],
                                       constant float2& destinationSize [[buffer(0)]]) {
            constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
            const float2 scale = float2(source.get_width(), source.get_height()) / destinationSize;
            const float2 center = position.xy * scale;
            const float2 radius = max(scale, 1.0);
            // Only include texel centers with positive weight.
            const int2 first = int2(floor(center - radius - 0.5)) + 1;
            const int2 last = int2(ceil(center + radius - 0.5)) - 1;
            float4 result = 0;
            float totalWeight = 0;
            for (int y = first.y; y <= last.y; y += 2) {
                const float2 tapY = pairedTap(y, center.y, radius.y);
                for (int x = first.x; x <= last.x; x += 2) {
                    const float2 tapX = pairedTap(x, center.x, radius.x);
                    const float weight = tapX.y * tapY.y;
                    result += source.sample(linear, float2(tapX.x, tapY.x)) * weight;
                    totalWeight += weight;
                }
            }
            return result / totalWeight;
        }
        """
}
