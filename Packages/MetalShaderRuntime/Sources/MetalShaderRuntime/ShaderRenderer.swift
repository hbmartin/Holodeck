import MetalKit
import Foundation
#if os(tvOS)
import QuartzCore
#endif

/// Matches ShaderUniforms in the runtime Metal source: 8 + 4 + 4 bytes.
nonisolated public struct ShaderUniforms {
    public var resolution: SIMD2<Float>
    public var time: Float
    public var padding: Float = 0
    public static func validateLayout() throws {
        guard MemoryLayout<Self>.size == 16, MemoryLayout<Self>.stride == 16,
              MemoryLayout<Self>.offset(of: \.resolution) == 0,
              MemoryLayout<Self>.offset(of: \.time) == 8,
              MemoryLayout<Self>.offset(of: \.padding) == 12 else {
            throw ShaderCompilationError.invalidUniformLayout
        }
    }
    public init(resolution: SIMD2<Float>, time: Float, padding: Float = 0) {
        self.resolution = resolution; self.time = time; self.padding = padding
    }
}

nonisolated public struct ShaderClock {
    public init() {}
    private var accumulated: TimeInterval = 0
    private var startedAt: TimeInterval?

    public mutating func reset(at now: TimeInterval, running: Bool) {
        accumulated = 0
        startedAt = running ? now : nil
    }

    public mutating func setRunning(_ running: Bool, at now: TimeInterval) {
        if running, startedAt == nil {
            startedAt = now
        } else if !running, let start = startedAt {
            accumulated += max(0, now - start)
            startedAt = nil
        }
    }

    public func elapsed(at now: TimeInterval) -> Float {
        Float(accumulated + (startedAt.map { max(0, now - $0) } ?? 0))
    }
}

// Generic types cannot hold static stored properties, so capture timing lives here.
nonisolated private enum CaptureTiming {
    static let timeout = Duration.seconds(10)
    static let resizeStallAge = Duration.seconds(10)
    static let resizeRecoveryAge = Duration.seconds(30)
    static let resizeTimeoutWait = Duration.seconds(5)
    static let minimumResizeRetryBudget = Duration.seconds(1)
}

nonisolated private struct CaptureClock {
    let now: @Sendable () -> Duration
    let sleepUntil: @Sendable (Duration) async throws -> Void

    init<C: Clock>(_ clock: C) where C.Duration == Duration {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleepUntil = { try await clock.sleep(until: origin.advanced(by: $0), tolerance: nil) }
    }
}

nonisolated private struct CaptureResizePreparation {
    let startedAt: Duration
    let captureID: UUID?
    let compilation: Task<Void, Never>
}

/// Draws a fullscreen ``ShaderProgram`` into an `MTKView`, animates its time uniform,
/// adapts drawable resolution to GPU cost, reports frame timing, and captures frames.
@MainActor
public final class ShaderRenderer<Program: ShaderProgram>: NSObject, MTKViewDelegate {
    private struct SnapshotRequest {
        enum Resize {
            case unchecked(preparationFailed: Bool = false)
            case waiting(retryingAfterFailure: Bool = false)
            case retryPending
            case failed
        }

        let id: UUID
        let program: Program
        let continuation: CheckedContinuation<Result<CapturedFrame<Program>, Error>, Never>
        let deadline: Duration
        var resize: Resize
        var startedResizePreparation = false
        private var elapsedActiveResizeWait: Duration = .zero
        private var activeResizeWaitStartedAt: Duration?

        init(id: UUID, program: Program,
             continuation: CheckedContinuation<Result<CapturedFrame<Program>, Error>, Never>,
             deadline: Duration, preparationFailed: Bool) {
            self.id = id
            self.program = program
            self.continuation = continuation
            self.deadline = deadline
            resize = .unchecked(preparationFailed: preparationFailed)
        }

        func hasResizeRetryBudget(at now: Duration) -> Bool {
            deadline - now >= CaptureTiming.minimumResizeRetryBudget
        }

        func activeResizeWait(at now: Duration) -> Duration {
            guard let start = activeResizeWaitStartedAt else { return elapsedActiveResizeWait }
            return elapsedActiveResizeWait + max(.zero, min(now, deadline) - start)
        }

        mutating func setResizeWaitRunning(_ running: Bool, at now: Duration) {
            switch resize {
            case .waiting, .retryPending:
                if running {
                    if activeResizeWaitStartedAt == nil { activeResizeWaitStartedAt = now }
                } else {
                    elapsedActiveResizeWait = activeResizeWait(at: now)
                    activeResizeWaitStartedAt = nil
                }
            case .unchecked, .failed:
                break
            }
        }
    }

    public let device: any MTLDevice
    /// The output canvas for ``captureFrame()``; `nil` disables capture.
    public let captureCanvas: CaptureCanvas?
    private let commandQueue: any MTLCommandQueue
    private let compiler: any ShaderCompiling
    private let now: @MainActor @Sendable () -> TimeInterval
    private weak var view: MTKView?
    private var pipeline: ShaderPipeline?
    private var selectionRequest: UInt64 = 0
    private var clock = ShaderClock()
    private var isActive = false
    private var policy = RenderingPolicy.standard
    private var quality = AdaptiveQuality()
    private var nativeDrawableSize = CGSize(width: 1, height: 1)
    private var timingGeneration: UInt64 = 0
    private var resolution = SIMD2<Float>(1, 1)
    private var interaction = ShaderInteractionUniforms()
    public private(set) var activeProgram: Program?
    /// Called only while drawing environment scenes.
    public var environment: (@MainActor @Sendable () -> ShaderEnvironmentUniforms)?
    public var readsEnvironment: Bool { pipeline?.readsEnvironment == true }
    public var acceptsInteraction: Bool { pipeline?.acceptsInteraction == true }

    /// Called with the presentation timestamp and GPU milliseconds of each delivered frame.
    public var onPresentedFrame: (@MainActor @Sendable (Double, Double?) -> Void)?
    /// Called whenever frame measurements restart (selection, activity, size or cadence changes).
    public var onMeasurementReset: (@MainActor @Sendable () -> Void)?
    #if os(tvOS)
    /// Called when the display cadence changes the attainable frame rate.
    public var onDisplayCadence: (@MainActor @Sendable (Double) -> Void)?
    /// Called on display ticks that delivered no new frame.
    public var onDisplayObservation: (@MainActor @Sendable (Double) -> Void)?
    private var displayCadence: Double?
    private var displayLink: CADisplayLink?
    private var completedFrame = false
    private var completedGPU: Double?
    #endif
    private let makeSnapshotResizePipeline: CaptureResizePipelineFactory
    private let snapshotClock: CaptureClock
    private var snapshotResizePipeline: (any MTLRenderPipelineState)?
    private var snapshotResizePreparations: [UUID: CaptureResizePreparation] = [:]
    private var lastSnapshotResizeStart: Duration?
    private var snapshotResizeRecoveryPair: Set<UUID>?
    private var snapshotEncodingID: UUID?
    private var snapshotRequest: SnapshotRequest?
    private var snapshotDeadline: Task<Void, Never>?

    @_spi(Testing) public var scheduledCaptureResizePreparationCount: Int { snapshotResizePreparations.count }

    isolated deinit {
        for preparation in snapshotResizePreparations.values {
            preparation.compilation.cancel()
        }
        #if os(tvOS)
        displayLink?.invalidate()
        #endif
    }

    /// Captures the next presented frame of the active program, aspect-fit onto ``captureCanvas``.
    ///
    /// Throws ``FrameCaptureError`` or `CancellationError`.
    public func captureFrame() async throws -> CapturedFrame<Program> {
        try Task.checkCancellation()
        guard captureCanvas != nil else { throw FrameCaptureError.captureDisabled }
        guard isActive, let program = activeProgram else {
            throw FrameCaptureError.noActiveProgram
        }
        expireSnapshotIfOverdue(at: snapshotClock.now())
        guard snapshotRequest == nil else {
            throw FrameCaptureError.busy
        }
        let id = UUID()
        let result: Result<CapturedFrame<Program>, Error> = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return await withCheckedContinuation { continuation in
                let deadline = snapshotClock.now() + CaptureTiming.timeout
                let preparationFailed = lastSnapshotResizeStart != nil &&
                    snapshotResizePipeline == nil && snapshotResizePreparations.isEmpty
                snapshotRequest = SnapshotRequest(id: id, program: program, continuation: continuation,
                                                  deadline: deadline, preparationFailed: preparationFailed)
                snapshotDeadline = Task { [weak self, snapshotClock] in
                    do { try await snapshotClock.sleepUntil(deadline) }
                    catch { return }
                    self?.timeOutSnapshot(id)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSnapshot(id)
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func cancelSnapshot(_ id: UUID) {
        guard let request = snapshotRequest, request.id == id else { return }
        resolveSnapshot(request, with: .failure(CancellationError()))
    }

    private func finishSnapshot(_ id: UUID, _ result: Result<CapturedFrame<Program>, Error>) {
        guard let request = snapshotRequest, request.id == id else { return }
        if snapshotClock.now() >= request.deadline {
            timeOutSnapshot(id)
        } else {
            resolveSnapshot(request, with: result)
        }
    }

    private func resolveSnapshot(_ request: SnapshotRequest, with result: Result<CapturedFrame<Program>, Error>) {
        snapshotRequest = nil
        snapshotEncodingID = nil
        snapshotDeadline?.cancel()
        snapshotDeadline = nil
        request.continuation.resume(returning: result)
    }

    private func expireSnapshotIfOverdue(at now: Duration) {
        guard let request = snapshotRequest, now >= request.deadline else { return }
        timeOutSnapshot(request.id)
    }

    private func timeOutSnapshot(_ id: UUID) {
        guard let request = snapshotRequest, request.id == id else { return }
        let error: FrameCaptureError
        if let resizeError = snapshotResizeTimeoutError(for: request, at: request.deadline) {
            error = resizeError
        } else if !isActive, snapshotEncodingID != id {
            error = .paused
        } else {
            error = .timedOut
        }
        resolveSnapshot(request, with: .failure(error))
    }

    private func snapshotResizeTimeoutError(for request: SnapshotRequest, at now: Duration) -> FrameCaptureError? {
        switch request.resize {
        case .unchecked:
            return nil
        case .failed:
            return .resizePreparationFailed
        case .retryPending:
            return isActive ? .resizePreparationFailed : nil
        case .waiting(let retryingAfterFailure):
            let attempts = snapshotResizePreparations
            let stalled = !attempts.isEmpty &&
                attempts.values.allSatisfy { now - $0.startedAt >= CaptureTiming.resizeStallAge }
            if stalled {
                let recoveryFailed = snapshotResizeRecoveryPair == Set(attempts.keys)
                let inheritedRecoveryStalled = attempts.count == 3 &&
                    attempts.values.allSatisfy { $0.captureID != request.id }
                if recoveryFailed || inheritedRecoveryStalled {
                    return .resizeRecoveryExhausted
                }
            }
            let waitedForResize = request.activeResizeWait(at: now) >= CaptureTiming.resizeTimeoutWait
            let waitingForRetry = retryingAfterFailure && attempts.values.contains { $0.captureID == request.id }
            if isActive ? (waitedForResize || waitingForRetry) : stalled {
                return .resizePreparationTimedOut
            }
            return nil
        }
    }

    private func prepareSnapshotResize(for request: SnapshotRequest, at now: Duration, retryingAfterFailure: Bool) {
        guard !request.startedResizePreparation, request.hasResizeRetryBudget(at: now) else { return }
        let attempts = snapshotResizePreparations
        switch attempts.count {
        case 0:
            break
        case 1:
            // A failed replacement still counts toward the launch interval.
            guard let lastSnapshotResizeStart,
                  now - lastSnapshotResizeStart >= CaptureTiming.resizeStallAge else { return }
        case 2:
            let pair = Set(attempts.keys)
            guard pair != snapshotResizeRecoveryPair,
                  attempts.values.allSatisfy({ now - $0.startedAt >= CaptureTiming.resizeRecoveryAge }) else { return }
            snapshotResizeRecoveryPair = pair
        default:
            return
        }
        snapshotRequest?.resize = .waiting(retryingAfterFailure: retryingAfterFailure)
        snapshotRequest?.startedResizePreparation = true
        startSnapshotResizePreparation(at: now, captureID: request.id)
    }

    private func startSnapshotResizePreparation(at now: Duration, captureID: UUID? = nil) {
        let id = UUID()
        let compilation = Task { [weak self, device, makeSnapshotResizePipeline] in
            let pipeline = try? await makeSnapshotResizePipeline(device)
            self?.completeSnapshotResizePreparation(id, pipeline: pipeline)
        }
        snapshotResizePreparations[id] = CaptureResizePreparation(startedAt: now, captureID: captureID,
                                                                  compilation: compilation)
        lastSnapshotResizeStart = now
    }

    private func completeSnapshotResizePreparation(_ id: UUID, pipeline: (any MTLRenderPipelineState)?) {
        guard snapshotResizePreparations[id] != nil else { return }
        let now = snapshotClock.now()
        expireSnapshotIfOverdue(at: now)
        snapshotResizePreparations.removeValue(forKey: id)
        guard snapshotResizePipeline == nil else { return }

        if let pipeline {
            snapshotResizePipeline = pipeline
            snapshotRequest?.resize = .unchecked()
            for preparation in snapshotResizePreparations.values {
                preparation.compilation.cancel()
            }
        } else if snapshotResizePreparations.isEmpty, let request = snapshotRequest, snapshotEncodingID != request.id {
            switch request.resize {
            case .unchecked:
                snapshotRequest?.resize = .unchecked(preparationFailed: true)
            case .waiting:
                if !request.startedResizePreparation, request.hasResizeRetryBudget(at: now) {
                    // Every completed attempt belonged to another capture or to launch warm-up.
                    snapshotRequest?.resize = .retryPending
                } else {
                    // A smaller next drawable can still be captured without the resize pipeline.
                    snapshotRequest?.resize = .failed
                    finishFailedSnapshotIfInactive(at: now)
                }
            case .retryPending, .failed:
                break
            }
        }
    }

    private func finishFailedSnapshotIfInactive(at now: Duration) {
        guard !isActive, let request = snapshotRequest, snapshotEncodingID != request.id else { return }
        let error: FrameCaptureError
        switch request.resize {
        case .failed:
            error = .resizePreparationFailed
        case .retryPending where !request.hasResizeRetryBudget(at: now):
            error = .paused
        default:
            return
        }
        finishSnapshot(request.id, .failure(error))
    }

    /// Encodes the readback of `source` for a pending capture. ``draw(in:)`` calls this for every frame.
    @_spi(Testing) public func encodeCapture(from source: any MTLTexture, animationTime: Float, commandBuffer: any MTLCommandBuffer) {
        guard let request = snapshotRequest, let canvas = captureCanvas else { return }
        let now = snapshotClock.now()
        guard now < request.deadline else {
            timeOutSnapshot(request.id)
            return
        }
        guard snapshotEncodingID != request.id else { return }
        guard request.program.id == activeProgram?.id, request.program.sourceHash == activeProgram?.sourceHash else {
            finishSnapshot(request.id, .failure(FrameCaptureError.programChanged))
            return
        }

        guard source.pixelFormat == CaptureResizer.pixelFormat else {
            finishSnapshot(request.id, .failure(FrameCaptureError.unsupportedPixelFormat))
            return
        }

        let drawableWidth = source.width, drawableHeight = source.height
        let contentRect = canvas.fittedRect(width: drawableWidth, height: drawableHeight)
        let fitRequiresResize = CGFloat(drawableWidth) > contentRect.width || CGFloat(drawableHeight) > contentRect.height
        let readbackSize = CaptureCanvas.boundedReadbackSize(
            width: fitRequiresResize ? Int(contentRect.width) : drawableWidth,
            height: fitRequiresResize ? Int(contentRect.height) : drawableHeight
        )
        do {
            let texture: any MTLTexture
            if fitRequiresResize || readbackSize.width != drawableWidth || readbackSize.height != drawableHeight {
                guard let snapshotResizePipeline else {
                    let retryingAfterFailure: Bool
                    switch request.resize {
                    case .failed:
                        throw FrameCaptureError.resizePreparationFailed
                    case .unchecked(let preparationFailed):
                        if preparationFailed, !request.hasResizeRetryBudget(at: now) {
                            throw FrameCaptureError.resizePreparationFailed
                        }
                        retryingAfterFailure = preparationFailed
                        snapshotRequest?.resize = .waiting()
                        snapshotRequest?.setResizeWaitRunning(isActive, at: now)
                    case .retryPending:
                        guard request.hasResizeRetryBudget(at: now) else {
                            throw FrameCaptureError.resizePreparationFailed
                        }
                        retryingAfterFailure = true
                    case .waiting:
                        retryingAfterFailure = false
                    }
                    prepareSnapshotResize(for: request, at: now, retryingAfterFailure: retryingAfterFailure)
                    return
                }
                let readbackRect = CGRect(x: 0, y: 0, width: readbackSize.width, height: readbackSize.height)
                texture = try CaptureResizer.encode(source, contentRect: readbackRect,
                    pipeline: snapshotResizePipeline, commandBuffer: commandBuffer)
            } else {
                texture = source
            }

            snapshotRequest?.resize = .unchecked()
            snapshotEncodingID = request.id
            let width = texture.width, height = texture.height
            let row = (width * 4 + 255) & ~255
            guard let buffer = device.makeBuffer(length: row * height, options: .storageModeShared) else {
                throw FrameCaptureError.allocationFailed
            }
            guard let blit = commandBuffer.makeBlitCommandEncoder() else {
                throw FrameCaptureError.frameCaptureFailed
            }
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1), to: buffer,
                      destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * height)
            blit.endEncoding()
            let capturedBuffer = SendableMetalBuffer(buffer)
            let id = request.id, program = request.program
            commandBuffer.addCompletedHandler { [weak self] command in
                guard command.status == .completed else {
                    Task { @MainActor in self?.finishSnapshot(id, .failure(FrameCaptureError.frameCaptureFailed)) }
                    return
                }
                let pixels = Data(bytes: capturedBuffer.value.contents(), count: row * height)
                Task.detached {
                    do {
                        let png = try canvas.encodePNG(pixels: pixels, width: width, height: height,
                                                       bytesPerRow: row, contentRect: contentRect)
                        let frame = CapturedFrame(program: program, png: png, animationTime: animationTime,
                                                  drawableWidth: drawableWidth, drawableHeight: drawableHeight)
                        await self?.finishSnapshot(id, .success(frame))
                    } catch { await self?.finishSnapshot(id, .failure(error)) }
                }
            }
        } catch { finishSnapshot(request.id, .failure(error)) }
    }

    /// Elapsed shader time; it advances only while the renderer is active.
    public var animationTime: Float { clock.elapsed(at: now()) }

    /// - Parameters:
    ///   - metalKitView: The view to draw into; its `device` must be set.
    ///   - compiler: Compiles programs for the view's device and ``CaptureResizer/pixelFormat``.
    ///   - now: A monotonic clock in seconds, such as `CACurrentMediaTime`.
    ///   - captureCanvas: The output size for ``captureFrame()``; `nil` disables capture.
    public convenience init?(metalKitView: MTKView, compiler: any ShaderCompiling,
                             now: @escaping @MainActor @Sendable () -> TimeInterval,
                             captureCanvas: CaptureCanvas?) {
        self.init(metalKitView: metalKitView, compiler: compiler, now: now, captureCanvas: captureCanvas,
                  captureResizePipeline: CaptureResizer.makePipeline, captureClock: ContinuousClock())
    }

    @_spi(Testing) public init?(metalKitView: MTKView, compiler: any ShaderCompiling,
                                now: @escaping @MainActor @Sendable () -> TimeInterval,
                                captureCanvas: CaptureCanvas?,
                                captureResizePipeline: @escaping CaptureResizePipelineFactory,
                                captureClock: any Clock<Duration>) {
        guard let device = metalKitView.device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.captureCanvas = captureCanvas
        commandQueue = queue
        self.compiler = compiler
        self.now = now
        makeSnapshotResizePipeline = captureResizePipeline
        snapshotClock = CaptureClock(captureClock)
        view = metalKitView
        super.init()
        bind(to: metalKitView)
        if captureCanvas != nil { startSnapshotResizePreparation(at: snapshotClock.now()) }
    }

    /// False means a newer selection superseded this result, including its errors.
    @discardableResult
    public func select(_ program: Program) async throws -> Bool {
        selectionRequest &+= 1
        let request = selectionRequest
        do {
            let pipeline = try await compiler.pipeline(for: program)
            guard request == selectionRequest else { return false }
            self.pipeline = pipeline
            activeProgram = program
            interaction = ShaderInteractionUniforms()
            clock.reset(at: now(), running: isActive)
            resetMeasurements()
            return true
        } catch {
            guard request == selectionRequest else { return false }
            throw error
        }
    }

    public func cancelPendingSelection() { selectionRequest &+= 1 }

    public func moveInteraction(by delta: SIMD2<Float>) {
        interaction.move(by: delta)
    }

    public func triggerInteractionRipple() {
        interaction.triggerRipple(at: animationTime)
    }

    public func setActive(_ active: Bool) {
        let snapshotNow = snapshotClock.now()
        expireSnapshotIfOverdue(at: snapshotNow)
        if active != isActive {
            resetMeasurements()
            snapshotRequest?.setResizeWaitRunning(active, at: snapshotNow)
        }
        isActive = active
        clock.setRunning(active, at: now())
        view?.isPaused = !active
        finishFailedSnapshotIfInactive(at: snapshotNow)
    }

    public func draw(in view: MTKView) {
        guard let pipelineState = pipeline?.state,
              let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        var uniforms = ShaderUniforms(resolution: resolution, time: animationTime)
        encoder.label = activeProgram?.label
        encoder.setRenderPipelineState(pipelineState)
        // Metal copies these bytes; no shared mutable GPU buffer is needed.
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
        interaction.bind(to: encoder)
        let conditions = readsEnvironment ? environment?() ?? .preview : .preview
        conditions.bind(to: encoder)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        encodeCapture(from: drawable.texture, animationTime: uniforms.time, commandBuffer: commandBuffer)
        let generation = timingGeneration
        #if os(tvOS)
        // tvOS omits MTLDrawable's presentation callback. Consume completed frames on
        // display ticks, counting at most one visible update per tick (dropped frames
        // do not inflate delivered FPS). GPU duration remains separate evidence.
        commandBuffer.addCompletedHandler { [weak self] command in
            guard command.status == .completed else { return }
            let duration = command.gpuEndTime > command.gpuStartTime && command.gpuStartTime > 0
                ? (command.gpuEndTime - command.gpuStartTime) * 1000 : nil
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.timingGeneration == generation else { return }
                self.completedFrame = true; self.completedGPU = duration
            }
        }
        #else
        let commandTiming = SendableMetalCommand(commandBuffer)
        drawable.addPresentedHandler { [weak self] presented in
            let timestamp = presented.presentedTime
            let command = commandTiming.value
            let duration = command.gpuEndTime > command.gpuStartTime && command.gpuStartTime > 0
                ? (command.gpuEndTime - command.gpuStartTime) * 1000 : nil
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.timingGeneration == generation else { return }
                self.onPresentedFrame?(timestamp > 0 ? timestamp : self.now(), duration)
            }
        }
        #endif
        if policy.adaptiveResolution {
            let generation = timingGeneration
            commandBuffer.addCompletedHandler { [weak self] buffer in
                let duration = buffer.gpuEndTime > buffer.gpuStartTime && buffer.gpuStartTime > 0
                    ? buffer.gpuEndTime - buffer.gpuStartTime : nil
                Task { @MainActor [weak self] in
                    guard let self, self.isActive, self.timingGeneration == generation else { return }
                    if self.quality.record(duration: duration, at: self.now()) != nil { self.updateDrawableSize() }
                }
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    public func bind(to metalKitView: MTKView) {
        if view !== metalKitView { view?.isPaused = true; view?.delegate = nil }
        view = metalKitView
        metalKitView.device = device
        metalKitView.colorPixelFormat = CaptureResizer.pixelFormat
        metalKitView.depthStencilPixelFormat = .invalid
        metalKitView.sampleCount = 1
        metalKitView.framebufferOnly = false
        metalKitView.clearColor = MTLClearColorMake(0, 0, 0, 1)
        metalKitView.preferredFramesPerSecond = policy.framesPerSecond
        metalKitView.autoResizeDrawable = !policy.adaptiveResolution
        metalKitView.isPaused = !isActive
        metalKitView.delegate = self
        #if os(tvOS)
        displayLink?.invalidate(); displayCadence = nil
        let target = DisplayLinkTarget { [weak self] link in self?.displayTick(link) }
        let displayLink = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.tick(_:)))
        displayLink.add(to: .main, forMode: .common)
        self.displayLink = displayLink
        #endif
        nativeDrawableSize = .zero
        resetMeasurements()
        mtkView(metalKitView, drawableSizeWillChange: metalKitView.drawableSize)
    }

    public func configure(_ policy: RenderingPolicy) {
        self.policy = policy
        view?.preferredFramesPerSecond = policy.framesPerSecond
        if policy.adaptiveResolution { view?.autoResizeDrawable = false }
        resetMeasurements()
    }

    /// The Mac adapter supplies backing-pixel size; adaptive scaling never changes view geometry.
    public func resize(nativeSize: CGSize) {
        guard nativeSize.width > 0, nativeSize.height > 0, nativeSize != nativeDrawableSize else { return }
        nativeDrawableSize = nativeSize
        resetMeasurements()
        updateDrawableSize()
    }

    #if os(tvOS)
    private func displayTick(_ link: CADisplayLink) {
        guard isActive else { return }
        let target = FramePacing.attainableTarget(displayFramesPerSecond: 1 / link.duration, preferred: Double(policy.framesPerSecond))
        if displayCadence == nil || abs(target - displayCadence!) > 0.1 {
            displayCadence = target
            view?.preferredFramesPerSecond = max(1, Int(target.rounded()))
            resetMeasurements(); onDisplayCadence?(target)
        }
        if completedFrame { onPresentedFrame?(link.timestamp, completedGPU) }
        else { onDisplayObservation?(link.timestamp) }
        completedFrame = false; completedGPU = nil
    }
    #endif

    private func resetMeasurements() {
        #if os(tvOS)
        completedFrame = false; completedGPU = nil
        #endif
        onMeasurementReset?()
        timingGeneration &+= 1
        quality.reset(at: now())
    }

    private func updateDrawableSize() {
        guard policy.adaptiveResolution else { return }
        let size = CGSize(width: max(1, (nativeDrawableSize.width * quality.scale).rounded()),
                          height: max(1, (nativeDrawableSize.height * quality.scale).rounded()))
        if view?.drawableSize != size { view?.drawableSize = size }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        resetMeasurements()
        resolution = SIMD2(Float(max(size.width, 1)), Float(max(size.height, 1)))
    }
}

// Metal owns GPU synchronization; these immutable references are read only after completion/presentation.
nonisolated private final class SendableMetalBuffer: @unchecked Sendable {
    let value: any MTLBuffer
    init(_ value: any MTLBuffer) { self.value = value }
}
nonisolated private final class SendableMetalCommand: @unchecked Sendable {
    let value: any MTLCommandBuffer
    init(_ value: any MTLCommandBuffer) { self.value = value }
}

#if os(tvOS)
/// CADisplayLink retains its target; the closure holds the renderer weakly.
@MainActor private final class DisplayLinkTarget: NSObject {
    private let onTick: @MainActor (CADisplayLink) -> Void
    init(_ onTick: @escaping @MainActor (CADisplayLink) -> Void) { self.onTick = onTick }
    @objc func tick(_ link: CADisplayLink) { onTick(link) }
}
#endif
