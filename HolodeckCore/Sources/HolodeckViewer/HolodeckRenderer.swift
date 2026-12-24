import Dependencies
import Foundation
import MetalKit
@_spi(Testing) import MetalShaderRuntime
import HolodeckCatalog
import HolodeckRequestModel

/// Holodeck renders catalog shaders.
public typealias Renderer = ShaderRenderer<ShaderDefinition>

extension RenderingPolicy {
    /// Native drawable resolution at 30 fps.
    public static let tv = Self(framesPerSecond: 30, adaptiveResolution: false)
    /// Adaptive drawable resolution at 30 fps.
    public static let mac = Self(framesPerSecond: 30, adaptiveResolution: true)
}

extension ShaderRenderer: SceneRendering where Program == ShaderDefinition {
    public var activeShader: ShaderDefinition? { activeProgram }

    /// Resolves the compiler factory and animation clock from the current dependencies,
    /// and captures request screenshots at 1280×720.
    public convenience init?(metalKitView: MTKView) {
        self.init(metalKitView: metalKitView, makeSnapshotResizePipeline: RequestScreenshotResizer.makePipeline)
    }

    convenience init?(metalKitView: MTKView, makeSnapshotResizePipeline: @escaping SnapshotResizePipelineFactory,
                      snapshotClock: any Clock<Duration> = ContinuousClock()) {
        guard let device = metalKitView.device else { return nil }
        @Dependency(\.shaderCompilerFactory) var compilerFactory
        @Dependency(\.monotonicTime) var monotonicTime
        self.init(metalKitView: metalKitView, compiler: compilerFactory(device, CaptureResizer.pixelFormat),
                  now: monotonicTime, captureCanvas: RequestScreenshot.canvas,
                  captureResizePipeline: makeSnapshotResizePipeline, captureClock: snapshotClock)
        @Dependency(\.sceneEnvironment) var sceneEnvironment
        environment = sceneEnvironment.uniforms
    }

    typealias SnapshotResizePipelineFactory = CaptureResizePipelineFactory

    var scheduledSnapshotResizePreparationCount: Int { scheduledCaptureResizePreparationCount }

    func encodeSnapshot(from source: any MTLTexture, animationTime: Float, commandBuffer: any MTLCommandBuffer) {
        encodeCapture(from: source, animationTime: animationTime, commandBuffer: commandBuffer)
    }
}
