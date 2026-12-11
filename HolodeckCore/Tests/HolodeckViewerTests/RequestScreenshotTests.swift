import Clocks
import CoreGraphics
import Dependencies
import Foundation
import ImageIO
import MetalKit
import XCTest
import zlib
import MetalShaderRuntime
@testable import HolodeckRequestModel
@testable import HolodeckViewer
import HolodeckTestSupport

@MainActor
final class RequestScreenshotTests: XCTestCase {
    private let black: [UInt8] = [0, 0, 0, 255]
    private let white: [UInt8] = [255, 255, 255, 255]

    func testCaptureRejectsNonRequestCanvasAndPrioritizesCancellation() async throws {
        let device = try metalDevice()
        let compiler = ShaderCompiler(device: device)

        let customView = MTKView(frame: .zero, device: device)
        let custom = try XCTUnwrap(Renderer(metalKitView: customView, compiler: compiler, now: { 0 },
                                            captureCanvas: CaptureCanvas(width: 640, height: 360)))
        await assertCaptureFailure("Request screenshots require a 1280×720 capture canvas.") {
            try await custom.captureSnapshot()
        }

        let request = Task { try await custom.captureSnapshot() }
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Cancelled capture unexpectedly succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        let disabledView = MTKView(frame: .zero, device: device)
        let disabled = try XCTUnwrap(Renderer(metalKitView: disabledView, compiler: compiler, now: { 0 },
                                              captureCanvas: nil))
        await assertCaptureFailure("Unable to capture screenshot.") {
            try await disabled.captureSnapshot()
        }
    }

    func testLargeDrawableMetadataPreservesOriginalDimensionsAndBounds() throws {
        let fitted = RequestScreenshot.fittedRect(width: 10_240, height: 2880)
        XCTAssertEqual(fitted, CGRect(x: 0, y: 180, width: 1280, height: 360))
        let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: 1280 * 360 * 4),
                                               width: 1280, height: 360, bytesPerRow: 1280 * 4, contentRect: fitted)
        var context = ShaderRequestContext(shader: TestCatalog.initialShader, screenshot: png,
                                           animationTime: 1, width: 10_240, height: 2880)
        let restored = try JSONDecoder().decode(ShaderRequestContext.self, from: JSONEncoder().encode(context))
        XCTAssertEqual(restored.drawableWidth, 10_240)
        XCTAssertEqual(restored.drawableHeight, 2880)
        XCTAssertNoThrow(try restored.validate())
        try assertPlacement(decodedImage(png), rect: fitted)

        for (width, height, valid) in [(1, 1, true), (32_768, 32_768, true), (0, 1, false),
                                       (1, 0, false), (32_769, 1, false), (1, 32_769, false)] {
            context.drawableWidth = width
            context.drawableHeight = height
            if valid {
                XCTAssertNoThrow(try context.validate())
            } else {
                XCTAssertThrowsError(try context.validate(), "Accepted \(width) × \(height)")
            }
        }
    }

    func testScreenshotByteLimitRejectsDecodableOversizedPNG() throws {
        let png = try RequestScreenshot.encode(pixels: Data([255, 255, 255, 255]),
                                               width: 1, height: 1, bytesPerRow: 4)
        let atLimit = paddedPNG(png, byteCount: 4_000_000)
        let overLimit = paddedPNG(png, byteCount: 4_000_001)
        for (fixture, byteCount) in [(atLimit, 4_000_000), (overLimit, 4_000_001)] {
            XCTAssertEqual(fixture.count, byteCount)
            let image = try decodedImage(fixture)
            XCTAssertEqual(image.width, 1280)
            XCTAssertEqual(image.height, 720)
            XCTAssertEqual(try pixel(in: image, x: 640, y: 360), white)
        }
        var context = ShaderRequestContext(shader: TestCatalog.initialShader, screenshot: atLimit,
                                           animationTime: 1, width: 1, height: 1)
        XCTAssertNoThrow(try context.validate())
        context.screenshot = overLimit
        XCTAssertThrowsError(try context.validate())
    }

    func testEncodeFillsCanvasWhenFitIsUpToTwoPixelsShort() throws {
        let canvas = CGRect(x: 0, y: 0, width: 1280, height: 720)
        for (width, height) in [(1000, 561), (1000, 562), (1000, 563), (2000, 1127)] {
            XCTAssertEqual(RequestScreenshot.fittedRect(width: width, height: height), canvas)
            let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: width * height * 4),
                                                   width: width, height: height, bytesPerRow: width * 4)
            try assertPlacement(decodedImage(png), rect: canvas)
        }
    }

    func testEncodeFitsWideTallAndStandardScenesWithOpaquePadding() throws {
        for (width, height, rect) in [
            (32, 10, CGRect(x: 0, y: 160, width: 1280, height: 400)),
            (9, 16, CGRect(x: 437, y: 0, width: 405, height: 720)),
            (16, 9, CGRect(x: 0, y: 0, width: 1280, height: 720)),
            (1000, 560, CGRect(x: 0, y: 1, width: 1280, height: 717)),
        ] {
            let png = try RequestScreenshot.encode(pixels: Data(repeating: 255, count: width * height * 4),
                                                   width: width, height: height, bytesPerRow: width * 4)
            try assertPlacement(decodedImage(png), rect: rect)
        }
    }

    func testOversizedMetalReadbackFitsAndFiltersFineDetail() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 7680, height: 2400, stripePeriod: 7, whitePixels: 2)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let rect = RequestScreenshot.fittedRect(width: source.width, height: source.height)
        XCTAssertEqual(rect, CGRect(x: 0, y: 160, width: 1280, height: 400))
        let readback = try RequestScreenshotResizer.encode(source, contentRect: rect, pipeline: pipeline, commandBuffer: commandBuffer)
        XCTAssertEqual(readback.width, 1280)
        XCTAssertEqual(readback.height, 400)
        XCTAssertEqual(readback.pixelFormat, .bgra8Unorm_srgb)
        let stride = readback.width * 4
        let buffer = try XCTUnwrap(device.makeBuffer(length: stride * readback.height, options: .storageModeShared))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: readback, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: readback.width, height: readback.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: buffer.length)
        blit.endEncoding()
        await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { _ in continuation.resume() }
            commandBuffer.commit()
        }
        XCTAssertEqual(commandBuffer.status, .completed, String(describing: commandBuffer.error))
        let png = try RequestScreenshot.encode(pixels: Data(bytes: buffer.contents(), count: buffer.length),
                                               width: readback.width, height: readback.height,
                                               bytesPerRow: stride, contentRect: rect)
        let image = try decodedImage(png)
        try assertPlacement(image, rect: rect)

        let sceneTop = image.height - Int(rect.maxY)
        let stripeValues = try (500..<514).map { x in
            try pixel(in: image, x: x, y: sceneTop + 128)[0]
        }
        XCTAssertTrue(stripeValues.allSatisfy { (120...175).contains($0) },
                      "Fine stripes should filter to intermediate gray: \(stripeValues)")
        let brightest = try XCTUnwrap(stripeValues.max())
        let darkest = try XCTUnwrap(stripeValues.min())
        XCTAssertLessThanOrEqual(brightest - darkest, 12, "Fine stripes should not alias")
        let patch = try pixel(in: image, x: 640, y: sceneTop + 256)
        for (sample, expected) in zip(patch, [188, 137, 99, 255]) {
            XCTAssertEqual(Double(sample), Double(expected), accuracy: 3)
        }

        // A linear-light step from 0.05 to 0.60 has sRGB endpoints of 63 and 203.
        let edge = try (633..<647).map { x in
            Int(try pixel(in: image, x: x, y: sceneTop + 188)[0])
        }
        XCTAssertEqual(Double(try XCTUnwrap(edge.first)), 63, accuracy: 2)
        XCTAssertEqual(Double(try XCTUnwrap(edge.last)), 203, accuracy: 2)
        XCTAssertTrue(edge.allSatisfy { (61...205).contains($0) }, "Edge colors should stay between the plateaus: \(edge)")
        XCTAssertTrue(zip(edge, edge.dropFirst()).allSatisfy { $0 <= $1 + 2 }, "Edge should transition monotonically: \(edge)")
    }

    func testDownscalePreservesBrightnessAcrossPreviousReadbackLimit() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try await activeRenderer(device: device)
        var brightness: [Double] = []
        for (width, height, period) in [(5120, 1600, 4 as UInt32), (7680, 2400, 6 as UInt32)] {
            let source = try renderedFixture(queue: queue, width: width, height: height,
                                             stripePeriod: period, whitePixels: period / 2)
            let context = try await capture(renderer, source: source, queue: queue)
            XCTAssertEqual(context.drawableWidth, width)
            XCTAssertEqual(context.drawableHeight, height)
            try context.validate()
            let image = try decodedImage(context.screenshot)
            let samples = try (500..<514).map { x in
                Double(try pixel(in: image, x: x, y: 288)[0])
            }
            let average = samples.reduce(0, +) / Double(samples.count)
            XCTAssertEqual(average, 188, accuracy: 3, "Half-intensity linear gray at \(width) × \(height)")
            brightness.append(average)
        }
        XCTAssertEqual(brightness[0], brightness[1], accuracy: 3)
    }

    func testResizePipelineWarmsBeforeCaptureAndOneFrameFinishesAfterPause() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        let rebound = MTKView(frame: .zero, device: device)
        renderer.bind(to: rebound)
        try await waitUntil { factory.attempts == 1 }

        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        try factory.resolve(1, with: .success(pipeline))
        try await waitForPreparation(1, factory: factory, clock: clock)

        let context = try await capture(renderer, source: nil, queue: queue) {
            try self.submitFrame(source, to: renderer, queue: queue)
            renderer.setActive(false)
            XCTAssertTrue(rebound.isPaused)
        }
        XCTAssertEqual(context.drawableWidth, 2560)
        XCTAssertEqual(factory.attempts, 1)
        try context.validate()
    }

    func testFailedResizePreparationCanCaptureSmallerFrameAndRetry() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        let large = try renderedFixture(queue: queue, width: 2560, height: 1440, stripePeriod: 2, whitePixels: 1)
        let small = try renderedFixture(queue: queue, width: 640, height: 360, stripePeriod: 2, whitePixels: 1)

        let shrunk = try await capture(renderer, source: small, queue: queue) {
            try self.submitFrame(large, to: renderer, queue: queue)
            try await self.waitUntil { clock.sleepers == 1 && factory.attempts == 1 }
            try factory.resolve(1, with: .failure(InjectedResizeFailure()))
            try await self.waitForPreparation(1, factory: factory, clock: clock)
        }
        XCTAssertEqual(shrunk.drawableWidth, 640)
        try shrunk.validate()

        do {
            _ = try await capture(renderer, source: large, queue: queue) {
                try self.submitFrame(large, to: renderer, queue: queue)
                try await self.waitUntil { clock.sleepers == 1 && factory.attempts == 2 }
                try factory.resolve(2, with: .failure(InjectedResizeFailure()))
                try await self.waitForPreparation(2, factory: factory, clock: clock)
            }
            XCTFail("Large capture succeeded after resize setup failed")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Couldn’t prepare resizing for this scene capture.")
        }

        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let retry = try await capture(renderer, source: large, queue: queue) {
            try self.submitFrame(large, to: renderer, queue: queue)
            try await self.waitUntil { factory.attempts == 3 }
            try factory.resolve(3, with: .success(pipeline))
        }
        try retry.validate()
        let cached = try await capture(renderer, source: large, queue: queue)
        try cached.validate()
        XCTAssertEqual(factory.attempts, 3)
    }

    func testCaptureJoiningExpiredPrewarmRetriesWithinItsOriginalBudget() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        try await waitUntil { factory.attempts == 1 }
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        await clock.clock.advance(by: .milliseconds(9800))

        let context = try await capture(renderer, source: source, queue: queue) {
            try self.submitFrame(source, to: renderer, queue: queue)
            try await self.waitUntil { clock.sleepers == 1 }
            await clock.clock.advance(by: .milliseconds(200))
            try self.submitFrame(source, to: renderer, queue: queue)
            try await self.waitUntil { factory.attempts == 2 }
            await clock.clock.advance(by: .milliseconds(9700))
            try factory.resolve(2, with: .success(pipeline))
        }
        try context.validate()
        XCTAssertEqual(factory.attempts, 2)
    }

    func testLatePrewarmSuccessIsUsableWithPendingOrFailedReplacement() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for replacementFailsFirst in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .seconds(10))

            let context = try await capture(renderer, source: source, queue: queue) {
                try self.submitFrame(source, to: renderer, queue: queue)
                try await self.waitUntil { factory.attempts == 2 }
                if replacementFailsFirst {
                    try factory.resolve(2, with: .failure(InjectedResizeFailure()))
                    try await self.waitForPreparation(2, factory: factory, clock: clock)
                    await clock.clock.advance(by: .seconds(1))
                    try self.submitFrame(source, to: renderer, queue: queue)
                    await clock.clock.advance()
                    XCTAssertEqual(factory.attempts, 2, "A failed replacement must still count toward the launch interval")
                }
                try factory.resolve(1, with: .success(pipeline))
            }
            try context.validate()
            XCTAssertFalse(factory.cancelled.contains(1))
            if !replacementFailsFirst {
                try factory.resolve(2, with: .failure(InjectedResizeFailure()))
                try await waitForPreparation(2, factory: factory, clock: clock)
            }

            let cached = try await capture(renderer, source: source, queue: queue)
            try cached.validate()
            XCTAssertEqual(factory.attempts, 2)
        }
    }

    func testCaptureTimeoutLeavesSetupStartedWithinBudgetForImmediateRetry() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        try await leaveResizePreparationPending(on: renderer, source: source, queue: queue, factory: factory,
                                                clock: clock, firstFrameAt: .seconds(9))

        let retry = try await capture(renderer, source: source, queue: queue) {
            try self.submitFrame(source, to: renderer, queue: queue)
            await clock.clock.advance()
            try factory.resolve(2, with: .success(pipeline))
        }
        try retry.validate()
        XCTAssertFalse(factory.cancelled.contains(2))
        XCTAssertEqual(factory.attempts, 2)
    }

    func testLateLargeDrawableReportsWarmupFailureBeforeOrAfterCaptureStarts() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for failsBeforeCapture in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .milliseconds(9999))
            if failsBeforeCapture {
                try factory.resolve(1, with: .failure(InjectedResizeFailure()))
                try await waitForPreparation(1, factory: factory, clock: clock)
            }
            await clock.clock.advance(by: .milliseconds(1))

            await assertCaptureFailure("Couldn’t prepare resizing for this scene capture.") {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    if !failsBeforeCapture {
                        await clock.clock.advance(by: .milliseconds(1))
                        try factory.resolve(1, with: .failure(InjectedResizeFailure()))
                        try await self.waitForPreparation(1, factory: factory, clock: clock)
                    }
                    await clock.clock.advance(by: .milliseconds(failsBeforeCapture ? 9950 : 9949))
                    try self.submitFrame(source, to: renderer, queue: queue)
                    XCTAssertEqual(renderer.scheduledSnapshotResizePreparationCount, 0)
                }
            }
            XCTAssertEqual(factory.attempts, 1)

            let next = try await capture(renderer, source: source, queue: queue) {
                try self.submitFrame(source, to: renderer, queue: queue)
                try await self.waitUntil { factory.attempts == 2 }
                try factory.resolve(2, with: .success(pipeline))
            }
            try next.validate()
            XCTAssertEqual(factory.attempts, 2)
        }
    }

    func testInheritedCompileFailureLetsRetryStartItsOwnCompile() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for freshAttemptSucceeds in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await leaveResizePreparationPending(on: renderer, source: source, queue: queue, factory: factory,
                                                    clock: clock)

            do {
                let retry = try await capture(renderer, source: source, queue: queue) {
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { clock.sleepers == 1 }
                    await clock.clock.advance(by: .milliseconds(200))
                    XCTAssertEqual(factory.attempts, 2)
                    try factory.resolve(2, with: .failure(InjectedResizeFailure()))
                    try await self.waitForPreparation(2, factory: factory, clock: clock)
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { factory.attempts == 3 }
                    await clock.clock.advance(by: .seconds(9))
                    try factory.resolve(3, with: freshAttemptSucceeds ? .success(pipeline) : .failure(InjectedResizeFailure()))
                }
                try retry.validate()
                XCTAssertTrue(freshAttemptSucceeds)
            } catch {
                XCTAssertFalse(freshAttemptSucceeds)
                XCTAssertEqual(error.localizedDescription, "Couldn’t prepare resizing for this scene capture.")
            }
            XCTAssertEqual(factory.attempts, 3)
        }
    }

    func testShortRetryReportsResizeTimeoutAfterWarmupFailure() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        try await waitUntil { factory.attempts == 1 }
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)

        await assertCaptureFailure("Scene capture timed out while waiting for resize setup. Try again.") {
            try await self.capture(renderer, source: nil, queue: queue) {
                try await self.waitUntil { clock.sleepers == 1 }
                await clock.clock.advance(by: .seconds(8))
                try self.submitFrame(source, to: renderer, queue: queue)
                await clock.clock.advance(by: .milliseconds(200))
                try factory.resolve(1, with: .failure(InjectedResizeFailure()))
                try await self.waitForPreparation(1, factory: factory, clock: clock)
                try self.submitFrame(source, to: renderer, queue: queue)
                try await self.waitUntil { factory.attempts == 2 }
                await clock.clock.advance(by: .milliseconds(1800))
            }
        }
        XCTAssertEqual(factory.attempts, 2)
    }

    func testCaptureRetriesFailedWarmupWithinItsBudget() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        try await waitUntil { factory.attempts == 1 }
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        let context = try await capture(renderer, source: source, queue: queue) {
            try self.submitFrame(source, to: renderer, queue: queue)
            try await self.waitUntil { clock.sleepers == 1 }
            await clock.clock.advance(by: .milliseconds(200))
            renderer.setActive(false)
            try factory.resolve(1, with: .failure(InjectedResizeFailure()))
            try await self.waitForPreparation(1, factory: factory, clock: clock)
            XCTAssertEqual(clock.sleepers, 1)
            renderer.setActive(true)
            try self.submitFrame(source, to: renderer, queue: queue)
            try await self.waitUntil { factory.attempts == 2 }
            try factory.resolve(2, with: .success(pipeline))
        }
        try context.validate()
        XCTAssertEqual(factory.attempts, 2)
    }

    func testPausedCaptureReportsResumeWhenResizeRetryNeverStarts() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let cases = [(inheritsEarlierCapture: false, pausesEarly: true),
                     (inheritsEarlierCapture: true, pausesEarly: true),
                     (inheritsEarlierCapture: false, pausesEarly: false)]

        for (inheritsEarlierCapture, pausesEarly) in cases {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            let inheritedAttempt = inheritsEarlierCapture ? 2 : 1
            if inheritsEarlierCapture {
                try await leaveResizePreparationPending(on: renderer, source: source, queue: queue, factory: factory,
                                                        clock: clock)
            } else {
                try await waitUntil { factory.attempts == 1 }
            }

            await assertCaptureFailure("Resume the viewer and try capturing again.") {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    try self.submitFrame(source, to: renderer, queue: queue)
                    if pausesEarly { renderer.setActive(false) }
                    await clock.clock.advance(by: .milliseconds(500))
                    try factory.resolve(inheritedAttempt, with: .failure(InjectedResizeFailure()))
                    try await self.waitForPreparation(inheritedAttempt, factory: factory, clock: clock)
                    XCTAssertEqual(clock.sleepers, 1)
                    XCTAssertEqual(renderer.scheduledSnapshotResizePreparationCount, 0)

                    if pausesEarly {
                        await clock.clock.advance(by: .milliseconds(9500))
                    } else {
                        await clock.clock.advance(by: .seconds(9))
                        renderer.setActive(false)
                    }
                }
            }
            XCTAssertEqual(factory.attempts, inheritedAttempt)
        }
    }

    func testLateInheritedFailureReportsSetupErrorWhileActiveOrPaused() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let setupError = "Couldn’t prepare resizing for this scene capture."

        for pauseBeforeFailure in [false, true] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await leaveResizePreparationPending(on: renderer, source: source, queue: queue, factory: factory,
                                                    clock: clock)

            await assertCaptureFailure(setupError) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { clock.sleepers == 1 }
                    if pauseBeforeFailure { renderer.setActive(false) }
                    await clock.clock.advance(by: .milliseconds(9500))
                    try factory.resolve(2, with: .failure(InjectedResizeFailure()))
                    try await self.waitForPreparation(2, factory: factory, clock: clock)
                    if !pauseBeforeFailure { try self.submitFrame(source, to: renderer, queue: queue) }
                }
            }
            XCTAssertEqual(factory.attempts, 2)
        }
    }

    func testResizeFailureBeforeFirstDrawableStillAllowsCaptureWithinBudget() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let large = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let small = try renderedFixture(queue: queue, width: 640, height: 360, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let captureError = "Couldn’t capture the playing shader. Try again."
        let setupError = "Couldn’t prepare resizing for this scene capture."
        let cases: [(drawable: (any MTLTexture)?, arrival: Duration, retries: Bool, error: String?)] = [
            (large, .milliseconds(9950), false, setupError),
            (large, .seconds(9), true, nil),
            (small, .milliseconds(9950), false, nil),
            (nil, .seconds(10), false, captureError),
        ]

        for (drawable, arrival, retries, expectedError) in cases {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await leaveResizePreparationPending(on: renderer, source: large, queue: queue, factory: factory,
                                                    clock: clock)

            do {
                let context = try await capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    await clock.clock.advance(by: .seconds(1))
                    try factory.resolve(2, with: .failure(InjectedResizeFailure()))
                    try await self.waitForPreparation(2, factory: factory, clock: clock)
                    XCTAssertEqual(clock.sleepers, 1)
                    await clock.clock.advance(by: arrival - .seconds(1))

                    if let drawable {
                        try self.submitFrame(drawable, to: renderer, queue: queue)
                        XCTAssertEqual(renderer.scheduledSnapshotResizePreparationCount, retries ? 1 : 0)
                        if retries {
                            try await self.waitUntil { factory.attempts == 3 }
                            try factory.resolve(3, with: .success(pipeline))
                            try await self.waitForPreparation(3, factory: factory, clock: clock)
                            try self.submitFrame(drawable, to: renderer, queue: queue)
                        }
                    }
                }
                try context.validate()
                XCTAssertNil(expectedError)
                XCTAssertEqual(context.drawableWidth, drawable?.width)
            } catch {
                XCTAssertEqual(error.localizedDescription, expectedError)
            }
            XCTAssertEqual(factory.attempts, retries ? 3 : 2)
        }
    }

    func testCancellingCaptureLeavesWarmupForNextCapture() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let factory = ControlledResizePipeline()
        defer { factory.close() }
        let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
        try await waitUntil { factory.attempts == 1 }
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        var result: Result<ShaderRequestContext, Error>?
        let request = Task {
            do { result = .success(try await renderer.captureSnapshot()) }
            catch { result = .failure(error) }
        }
        defer { request.cancel() }
        try await waitUntil { clock.sleepers == 1 }
        try submitFrame(source, to: renderer, queue: queue)
        request.cancel()
        try await waitUntil { result != nil }
        XCTAssertThrowsError(try XCTUnwrap(result).get()) { XCTAssertTrue($0 is CancellationError) }

        let retry = try await capture(renderer, source: source, queue: queue) {
            try self.submitFrame(source, to: renderer, queue: queue)
            try factory.resolve(1, with: .success(pipeline))
        }
        try retry.validate()
        XCTAssertFalse(factory.cancelled.contains(1))
        XCTAssertEqual(factory.attempts, 1)
    }

    func testCancellationWinsOnEitherSideOfDeadlineSettlement() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for settlesDeadlineFirst in [false, true] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }

            var result: Result<ShaderRequestContext, Error>?
            let request = Task {
                do { result = .success(try await renderer.captureSnapshot()) }
                catch { result = .failure(error) }
            }
            defer { request.cancel() }
            try await waitUntil { clock.sleepers == 1 }
            clock.advanceNowWithoutWakingSleepers(by: .milliseconds(9900))
            request.cancel()
            // Keep the main actor occupied until the capture deadline has passed.
            clock.advanceNowWithoutWakingSleepers(by: .milliseconds(150))
            if settlesDeadlineFirst {
                renderer.setActive(false)
                renderer.setActive(true)
            }
            try await waitUntil { result != nil }
            XCTAssertThrowsError(try XCTUnwrap(result).get()) { error in
                XCTAssertTrue(error is CancellationError, "Deadline settled first: \(settlesDeadlineFirst), got \(error)")
            }

            XCTAssertEqual(renderer.scheduledSnapshotResizePreparationCount, 1)
            try factory.resolve(1, with: .success(pipeline))
            try await waitUntil { renderer.scheduledSnapshotResizePreparationCount == 0 }
            let next = try await capture(renderer, source: source, queue: queue)
            try next.validate()
            XCTAssertFalse(factory.cancelled.contains(1))
            XCTAssertEqual(factory.attempts, 1)
        }
    }

    func testStalledPrewarmAtCaptureDeadlineDoesNotStartLastMomentReplacement() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)

        for submitLateFrame in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .milliseconds(100))

            await assertCaptureFailure("Scene capture timed out while waiting for resize setup. Try again.") {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { clock.sleepers == 1 }
                    await clock.clock.advance(by: .milliseconds(9950))
                    if submitLateFrame {
                        try self.submitFrame(source, to: renderer, queue: queue)
                    }
                    await clock.clock.advance(by: .milliseconds(50))
                }
            }
            XCTAssertEqual(factory.attempts, 1, "Late frame submitted: \(submitLateFrame)")
        }
    }

    func testStalledPairAllowsOneRecoveryCompile() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let resizeTimeout = "Scene capture timed out while waiting for resize setup. Try again."
        let recoveryExhausted = "Scene capture resize setup is stalled. Quit and reopen Holodeck."

        for recoveryFails in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .seconds(10))

            await assertCaptureFailure(resizeTimeout) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    // The replacement starts on the first drawable and is younger than the capture at timeout.
                    await clock.clock.advance(by: .milliseconds(16))
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { factory.attempts == 2 }
                    await clock.clock.advance(by: .milliseconds(9984))
                }
            }

            await clock.clock.advance(by: .seconds(20))
            await assertCaptureFailure(recoveryFails ? recoveryExhausted : resizeTimeout) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    try self.submitFrame(source, to: renderer, queue: queue)
                    XCTAssertEqual(renderer.scheduledSnapshotResizePreparationCount, 2,
                                   "The younger attempt is still under 30 seconds old")
                    await clock.clock.advance(by: .milliseconds(16))
                    try self.submitFrame(source, to: renderer, queue: queue)
                    XCTAssertEqual(renderer.scheduledSnapshotResizePreparationCount, 3)
                    try await self.waitUntil { factory.attempts == 3 }
                    if recoveryFails {
                        try factory.resolve(3, with: .failure(InjectedResizeFailure()))
                        try await self.waitForPreparation(3, factory: factory, clock: clock)
                    }
                    await clock.clock.advance(by: .milliseconds(9984))
                }
            }

            // Further captures cannot launch a fourth compile, even after the failed recovery job returns.
            for _ in 0..<2 {
                await assertCaptureFailure(recoveryExhausted) {
                    try await self.capture(renderer, source: nil, queue: queue) {
                        try await self.waitUntil { clock.sleepers == 1 }
                        try self.submitFrame(source, to: renderer, queue: queue)
                        await clock.clock.advance(by: .seconds(10))
                    }
                }
                XCTAssertEqual(factory.attempts, 3)
            }

            let recovered = try await capture(renderer, source: source, queue: queue) {
                try self.submitFrame(source, to: renderer, queue: queue)
                try factory.resolve(1, with: .success(pipeline))
            }
            try recovered.validate()
            XCTAssertFalse(factory.cancelled.contains(1))
            XCTAssertEqual(factory.attempts, 3)
        }
    }

    func testCaptureThatStartsRecoveryGetsOrdinaryTimeoutEvenIfDeadlineWakesLate() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let resizeTimeout = "Scene capture timed out while waiting for resize setup. Try again."

        for (firstFrameDelay, wakeDelay) in [(Duration.zero, Duration.zero), (.milliseconds(16), .milliseconds(20))] {
            let clock = SnapshotTestClock(wakeDelay: wakeDelay)
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .seconds(10))

            await assertCaptureFailure(resizeTimeout) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { factory.attempts == 2 }
                    await clock.clock.advance(by: .seconds(10) + wakeDelay)
                }
            }
            await clock.clock.advance(by: .seconds(20) - wakeDelay)

            await assertCaptureFailure(resizeTimeout) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    await clock.clock.advance(by: firstFrameDelay)
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { factory.attempts == 3 }
                    await clock.clock.advance(by: .seconds(10) - firstFrameDelay + wakeDelay)
                }
            }

            await assertCaptureFailure("Scene capture resize setup is stalled. Quit and reopen Holodeck.") {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    try self.submitFrame(source, to: renderer, queue: queue)
                    await clock.clock.advance(by: .seconds(10) + wakeDelay)
                }
            }

            let context = try await capture(renderer, source: source, queue: queue) {
                try factory.resolve(3, with: .success(pipeline))
            }
            try context.validate()
            XCTAssertEqual(factory.attempts, 3)
        }
    }

    func testCaptureResumesAfterPauseAroundPrewarmExpiry() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for pauseBeforeExpiry in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .seconds(9))

            let context = try await capture(renderer, source: source, queue: queue) {
                try self.submitFrame(source, to: renderer, queue: queue)
                try await self.waitUntil { clock.sleepers == 1 }
                if pauseBeforeExpiry { renderer.setActive(false) }
                await clock.clock.advance(by: .seconds(1))
                if !pauseBeforeExpiry { renderer.setActive(false) }
                try factory.resolve(1, with: .success(pipeline))
                try await self.waitForPreparation(1, factory: factory, clock: clock)
                await clock.clock.advance(by: .seconds(1))
                XCTAssertEqual(clock.sleepers, 1, "Pause before expiry: \(pauseBeforeExpiry)")
                renderer.setActive(true)
            }
            try context.validate()
            XCTAssertEqual(factory.attempts, 1)
        }
    }

    func testPausedCaptureDeadlineDistinguishesReadyAndStalledResize() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for setupSucceeds in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            await clock.clock.advance(by: .seconds(1))

            let timeout = setupSucceeds ? "Resume the viewer and try capturing again."
                : "Scene capture timed out while waiting for resize setup. Try again."
            await assertCaptureFailure(timeout) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { clock.sleepers == 1 }
                    renderer.setActive(false)
                    if setupSucceeds {
                        try factory.resolve(1, with: .success(pipeline))
                        try await self.waitForPreparation(1, factory: factory, clock: clock)
                    }
                    await clock.clock.advance(by: .seconds(9))
                    XCTAssertEqual(clock.sleepers, 1, "Setup succeeded while paused: \(setupSucceeds)")
                    await clock.clock.advance(by: .seconds(1))
                }
            }
        }
    }

    func testLateDeadlineCallbackDoesNotChangePausedResizeTimeoutMessage() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)

        for wakeDelay in [Duration.zero, .milliseconds(20)] {
            let clock = SnapshotTestClock(wakeDelay: wakeDelay)
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            try factory.resolve(1, with: .failure(InjectedResizeFailure()))
            try await waitForPreparation(1, factory: factory, clock: clock)

            await assertCaptureFailure("Resume the viewer and try capturing again.") {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    await clock.clock.advance(by: .milliseconds(16))
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { factory.attempts == 2 }
                    await clock.clock.advance(by: .milliseconds(5984))
                    renderer.setActive(false)
                    await clock.clock.advance(by: .seconds(4) + wakeDelay)
                }
            }
            XCTAssertEqual(factory.attempts, 2)
        }
    }

    func testViewerActivityChangeAfterDeadlinePreservesTimeoutMessage() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())

        for wasPaused in [false, true] {
            for wakeDelay in [Duration.zero, .milliseconds(20)] {
                let clock = SnapshotTestClock(wakeDelay: wakeDelay)
                let factory = ControlledResizePipeline()
                defer { factory.close() }
                let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
                let error = wasPaused ? "Resume the viewer and try capturing again."
                    : "Couldn’t capture the playing shader. Try again."

                await assertCaptureFailure(error) {
                    try await self.capture(renderer, source: nil, queue: queue) {
                        try await self.waitUntil { clock.sleepers == 1 }
                        if wasPaused { renderer.setActive(false) }
                        await clock.clock.advance(by: .milliseconds(10010))
                        renderer.setActive(wasPaused)
                        try await self.waitUntil { clock.sleepers == 0 }
                    }
                }
            }
        }
    }

    func testResizeCompletionAfterDeadlinePreservesTimeoutMessageAndCachesSuccess() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)

        for succeeds in [false, true] {
            for wakeDelay in [Duration.zero, .milliseconds(20)] {
                let clock = SnapshotTestClock(wakeDelay: wakeDelay)
                let factory = ControlledResizePipeline()
                defer { factory.close() }
                let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
                try await waitUntil { factory.attempts == 1 }
                try factory.resolve(1, with: .failure(InjectedResizeFailure()))
                try await waitForPreparation(1, factory: factory, clock: clock)
                let error = succeeds ? "Scene capture timed out while waiting for resize setup. Try again."
                    : "Resume the viewer and try capturing again."

                await assertCaptureFailure(error) {
                    try await self.capture(renderer, source: nil, queue: queue) {
                        try await self.waitUntil { clock.sleepers == 1 }
                        await clock.clock.advance(by: .milliseconds(16))
                        try self.submitFrame(source, to: renderer, queue: queue)
                        try await self.waitUntil { factory.attempts == 2 }
                        if !succeeds { renderer.setActive(false) }
                        await clock.clock.advance(by: .milliseconds(9994))
                        try factory.resolve(2, with: succeeds ? .success(pipeline) : .failure(InjectedResizeFailure()))
                        try await self.waitForPreparation(2, factory: factory, clock: clock)
                        try await self.waitUntil { clock.sleepers == 0 }
                    }
                }

                if succeeds {
                    let next = try await capture(renderer, source: source, queue: queue)
                    try next.validate()
                }
                XCTAssertEqual(factory.attempts, 2)
            }
        }
    }

    func testResizeTimeoutCountsOnlyActiveTimeAcrossPause() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let cases: [(activeBeforePause: Duration, paused: Duration, expectedError: String)] = [
            (.milliseconds(100), .milliseconds(9800), "Couldn’t capture the playing shader. Try again."),
            (.seconds(3), .seconds(4), "Scene capture timed out while waiting for resize setup. Try again."),
        ]

        for (activeBeforePause, paused, expectedError) in cases {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }

            await assertCaptureFailure(expectedError) {
                try await self.capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    try self.submitFrame(source, to: renderer, queue: queue)
                    await clock.clock.advance(by: activeBeforePause)
                    renderer.setActive(false)
                    await clock.clock.advance(by: paused)
                    renderer.setActive(true)
                    await clock.clock.advance(by: .seconds(10) - activeBeforePause - paused)
                }
            }
        }
    }

    func testCaptureDeadlineUsesPreparationOutcomeWhenNoFrameArrives() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let cases: [(Result<any MTLRenderPipelineState, any Error>, String)] = [
            (.failure(InjectedResizeFailure()), "Couldn’t prepare resizing for this scene capture."),
            (.success(pipeline), "Couldn’t capture the playing shader. Try again."),
        ]
        for (outcome, expectedError) in cases {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)

            do {
                _ = try await capture(renderer, source: nil, queue: queue) {
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { clock.sleepers == 1 && factory.attempts == 1 }
                    try factory.resolve(1, with: outcome)
                    try await self.waitForPreparation(1, factory: factory, clock: clock)
                    await clock.clock.advance(by: .seconds(10))
                }
                XCTFail("Capture succeeded without a frame after preparation")
            } catch {
                XCTAssertEqual(error.localizedDescription, expectedError)
            }
        }
    }

    func testResizeFailureFinishesIfViewerPausesBeforeOrAfterFailure() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)

        for pauseFirst in [true, false] {
            let clock = SnapshotTestClock()
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            try await waitUntil { factory.attempts == 1 }
            try factory.resolve(1, with: .failure(InjectedResizeFailure()))
            try await waitForPreparation(1, factory: factory, clock: clock)

            do {
                _ = try await capture(renderer, source: nil, queue: queue) {
                    try self.submitFrame(source, to: renderer, queue: queue)
                    try await self.waitUntil { clock.sleepers == 1 && factory.attempts == 2 }
                    if pauseFirst { renderer.setActive(false) }
                    try factory.resolve(2, with: .failure(CancellationError()))
                    try await self.waitForPreparation(2, factory: factory, clock: clock)
                    if !pauseFirst { renderer.setActive(false) }
                }
                XCTFail("Paused capture succeeded after resize setup failed")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Couldn’t prepare resizing for this scene capture.",
                               "Pause before the failure: \(pauseFirst)")
            }
        }
    }

    func testSubmittedReadbackStillHasTenSecondDeadline() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let clock = SnapshotTestClock()
        let renderer = try await activeRenderer(device: device, clock: clock)
        let source = try renderedFixture(queue: queue, width: 640, height: 360, stripePeriod: 2, whitePixels: 1)
        let readbackAllowed = try XCTUnwrap(device.makeSharedEvent())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        defer { readbackAllowed.signaledValue = 1 }

        await assertCaptureFailure("Couldn’t capture the playing shader. Try again.") {
            try await self.capture(renderer, source: nil, queue: queue) {
                try await self.waitUntil { clock.sleepers == 1 }
                await clock.clock.advance(by: .milliseconds(9900))
                command.encodeWaitForEvent(readbackAllowed, value: 1)
                renderer.encodeSnapshot(from: source, animationTime: 3, commandBuffer: command)
                command.commit()
                await clock.clock.advance(by: .milliseconds(100))
            }
        }
        XCTAssertNotEqual(command.status, .completed)

        let retry = try await capture(renderer, source: source, queue: queue) {
            readbackAllowed.signaledValue = 1
            try await self.waitUntil { command.status == .completed }
        }
        try retry.validate()
        XCTAssertEqual(retry.animationTime, 1)
    }

    func testReadbackResultUsesDeadlineEvenWhileWatchdogIsDelayed() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 640, height: 360, stripePeriod: 2, whitePixels: 1)

        for releaseAt in [.milliseconds(9999), Duration.seconds(10), .milliseconds(10010)] {
            let clock = SnapshotTestClock(wakeDelay: .seconds(1))
            let factory = ControlledResizePipeline()
            defer { factory.close() }
            let renderer = try await activeRenderer(device: device, makePipeline: factory.make, clock: clock)
            let readbackAllowed = try XCTUnwrap(device.makeSharedEvent())
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            defer { readbackAllowed.signaledValue = 1 }

            do {
                let context = try await capture(renderer, source: nil, queue: queue) {
                    try await self.waitUntil { clock.sleepers == 1 }
                    await clock.clock.advance(by: .milliseconds(9900))
                    command.encodeWaitForEvent(readbackAllowed, value: 1)
                    renderer.encodeSnapshot(from: source, animationTime: 3, commandBuffer: command)
                    command.commit()
                    await clock.clock.advance(by: releaseAt - .milliseconds(9900))
                    XCTAssertEqual(clock.sleepers, 1)
                    readbackAllowed.signaledValue = 1
                }
                try context.validate()
                XCTAssertLessThan(releaseAt, .seconds(10))
                XCTAssertEqual(context.animationTime, 3)
            } catch {
                XCTAssertGreaterThanOrEqual(releaseAt, .seconds(10))
                XCTAssertEqual(error.localizedDescription, "Couldn’t capture the playing shader. Try again.")
            }
        }
    }

    func testCaptureRejectsUnsupportedPixelFormatAtBothSizes() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try await activeRenderer(device: device)
        for (width, height) in [(640, 360), (2560, 1440)] {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: width, height: height, mipmapped: false)
            let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            do {
                _ = try await capture(renderer, source: source, queue: queue)
                XCTFail("Capture accepted an unsupported pixel format")
            } catch {
                XCTAssertEqual(error.localizedDescription, "The scene capture uses an unsupported pixel format.")
            }
        }
    }

    func testMissingResizeEncoderReportsFrameCaptureFailure() async throws {
        let device = try metalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let source = try renderedFixture(queue: queue, width: 2560, height: 800, stripePeriod: 2, whitePixels: 1)
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let pipeline = try await RequestScreenshotResizer.makePipeline(device: device)
        let rect = RequestScreenshot.fittedRect(width: source.width, height: source.height)

        XCTAssertThrowsError(try RequestScreenshotResizer.encode(source, contentRect: rect, pipeline: pipeline,
                                                                commandBuffer: commandBuffer, makeEncoder: { _, _ in nil })) {
            XCTAssertEqual($0.localizedDescription, "Frame capture failed.")
        }
    }

    private func metalDevice() throws -> any MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is unavailable on this host") }
        return device
    }

    private func activeRenderer(device: any MTLDevice,
                                makePipeline: @escaping Renderer.SnapshotResizePipelineFactory = RequestScreenshotResizer.makePipeline,
                                clock: any Clock<Duration> = ContinuousClock()) async throws -> Renderer {
        let view = MTKView(frame: .zero, device: device)
        let renderer = try withDependencies {
            $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
            $0.monotonicTime = { 0 }
        } operation: {
            try XCTUnwrap(Renderer(metalKitView: view, makeSnapshotResizePipeline: makePipeline, snapshotClock: clock))
        }
        _ = try await renderer.select(TestCatalog.initialShader)
        renderer.setActive(true)
        return renderer
    }

    private func capture(_ renderer: Renderer, source: (any MTLTexture)?, queue: any MTLCommandQueue,
                         initialFrames: () async throws -> Void = {}) async throws -> ShaderRequestContext {
        var result: Result<ShaderRequestContext, Error>?
        let (started, notification) = AsyncStream<Void>.makeStream()
        let request = Task {
            // This main-actor task can run after captureSnapshot registers its continuation and suspends.
            Task { notification.finish() }
            do { result = .success(try await renderer.captureSnapshot()) }
            catch { result = .failure(error) }
        }
        defer { request.cancel() }
        for await _ in started {}
        try await initialFrames()
        let deadline = ContinuousClock.now + .seconds(15)
        while result == nil && ContinuousClock.now < deadline {
            if let source { try submitFrame(source, to: renderer, queue: queue) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try XCTUnwrap(result, "Screenshot did not finish with submitted frames").get()
    }

    private func assertCaptureFailure(_ expected: String, file: StaticString = #filePath, line: UInt = #line,
                                      _ capture: () async throws -> ShaderRequestContext) async {
        do {
            _ = try await capture()
            XCTFail("Capture unexpectedly succeeded", file: file, line: line)
        } catch {
            XCTAssertEqual(error.localizedDescription, expected, file: file, line: line)
        }
    }

    private func leaveResizePreparationPending(on renderer: Renderer, source: any MTLTexture,
                                                queue: any MTLCommandQueue, factory: ControlledResizePipeline,
                                                clock: SnapshotTestClock,
                                                firstFrameAt: Duration = .milliseconds(200)) async throws {
        try await waitUntil { factory.attempts == 1 }
        try factory.resolve(1, with: .failure(InjectedResizeFailure()))
        try await waitForPreparation(1, factory: factory, clock: clock)

        await assertCaptureFailure("Scene capture timed out while waiting for resize setup. Try again.") {
            try await self.capture(renderer, source: nil, queue: queue) {
                try await self.waitUntil { clock.sleepers == 1 }
                await clock.clock.advance(by: firstFrameAt)
                try self.submitFrame(source, to: renderer, queue: queue)
                try await self.waitUntil { factory.attempts == 2 }
                await clock.clock.advance(by: .seconds(10) - firstFrameAt)
            }
        }
    }

    private func waitForPreparation(_ attempt: Int, factory: ControlledResizePipeline,
                                    clock: SnapshotTestClock) async throws {
        try await waitUntil { factory.completed.contains(attempt) }
        await clock.clock.advance()
    }

    private func submitFrame(_ source: any MTLTexture, to renderer: Renderer, queue: any MTLCommandQueue) throws {
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        renderer.encodeSnapshot(from: source, animationTime: 1, commandBuffer: commandBuffer)
        commandBuffer.commit()
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        _ = try XCTUnwrap(try condition() ? true : nil, "Screenshot test did not reach its expected state")
    }

    private func renderedFixture(queue: any MTLCommandQueue, width: Int, height: Int,
                                 stripePeriod: UInt32, whitePixels: UInt32) throws -> any MTLTexture {
        let device = queue.device
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let source = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;

            vertex float4 captureVertex(uint i [[vertex_id]]) {
                return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0, 1);
            }

            fragment float4 captureFragment(float4 position [[position]], constant uint4& fixture [[buffer(0)]]) {
                float row = position.y / float(fixture.y);
                if (row >= 0.20 && row < 0.43) {
                    float shade = uint(position.x) % fixture.z < fixture.w ? 1.0 : 0.0;
                    return float4(shade, shade, shade, 1);
                }
                if (row >= 0.45 && row < 0.49) {
                    float shade = position.x < float(fixture.x) / 2.0 ? 0.05 : 0.60;
                    return float4(shade, shade, shade, 1);
                }
                if (row >= 0.58 && row < 0.80) {
                    return float4(0.5, 0.25, 0.125, 1);
                }
                return float4(1);
            }
            """, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = try XCTUnwrap(library.makeFunction(name: "captureVertex"))
        pipeline.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "captureFragment"))
        pipeline.colorAttachments[0].pixelFormat = descriptor.pixelFormat
        let pipelineState = try device.makeRenderPipelineState(descriptor: pipeline)
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = source
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let render = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
        render.setRenderPipelineState(pipelineState)
        var fixture = SIMD4(UInt32(width), UInt32(height), stripePeriod, whitePixels)
        render.setFragmentBytes(&fixture, length: MemoryLayout<SIMD4<UInt32>>.size, index: 0)
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed, String(describing: commandBuffer.error))
        return source
    }

    private func paddedPNG(_ png: Data, byteCount: Int) -> Data {
        // Include a valid ancillary chunk immediately before IEND.
        let payloadSize = byteCount - png.count - 12
        let keyword = Data("Padding\0".utf8)
        var chunk = Data("tEXt".utf8)
        chunk.append(keyword)
        chunk.append(Data(repeating: 65, count: payloadSize - keyword.count))
        let checksum = chunk.withUnsafeBytes { bytes in
            crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count))
        }

        var padded = Data(png.dropLast(12))
        var length = UInt32(payloadSize).bigEndian
        var crc = UInt32(checksum).bigEndian
        withUnsafeBytes(of: &length) { padded.append(contentsOf: $0) }
        padded.append(chunk)
        withUnsafeBytes(of: &crc) { padded.append(contentsOf: $0) }
        padded.append(png.suffix(12))
        return padded
    }

    private func decodedImage(_ png: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func assertPlacement(_ image: CGImage, rect: CGRect) throws {
        XCTAssertEqual(image.width, 1280)
        XCTAssertEqual(image.height, 720)
        let minX = Int(rect.minX), maxX = Int(rect.maxX), midX = Int(rect.midX)
        let minY = image.height - Int(rect.maxY), maxY = image.height - Int(rect.minY)
        let midY = (minY + maxY) / 2
        for (x, y) in [(minX, midY), (maxX - 1, midY), (midX, minY), (midX, maxY - 1)] {
            XCTAssertEqual(try pixel(in: image, x: x, y: y), white, "Scene at (\(x), \(y))")
        }
        for (x, y) in [(minX - 1, midY), (maxX, midY), (midX, minY - 1), (midX, maxY)]
            where (0..<1280).contains(x) && (0..<720).contains(y) {
            XCTAssertEqual(try pixel(in: image, x: x, y: y), black, "Padding at (\(x), \(y))")
        }
    }

    private func pixel(in image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setBlendMode(.copy)
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return rgba
    }
}

private struct InjectedResizeFailure: Error {}

@MainActor
private final class ControlledResizePipeline {
    private(set) var attempts = 0
    private(set) var completed: Set<Int> = []
    private(set) var cancelled: Set<Int> = []
    private var waiting: [Int: CheckedContinuation<any MTLRenderPipelineState, any Error>] = [:]

    func make(device: any MTLDevice) async throws -> any MTLRenderPipelineState {
        attempts += 1
        let attempt = attempts
        defer {
            if Task.isCancelled { cancelled.insert(attempt) }
            completed.insert(attempt)
        }
        return try await withCheckedThrowingContinuation { waiting[attempt] = $0 }
    }

    func resolve(_ attempt: Int, with result: Result<any MTLRenderPipelineState, any Error>) throws {
        try XCTUnwrap(waiting.removeValue(forKey: attempt)).resume(with: result)
    }

    func close() {
        for continuation in waiting.values { continuation.resume(throwing: CancellationError()) }
        waiting.removeAll()
    }
}

private final class SnapshotTestClock: Clock, @unchecked Sendable {
    let clock = TestClock<Duration>()
    private let lock = NSLock()
    private var pending = 0
    private var reportedTimeOffset: Duration = .zero
    private let wakeDelay: Duration

    init(wakeDelay: Duration = .zero) {
        self.wakeDelay = wakeDelay
    }

    var now: TestClock<Duration>.Instant { clock.now.advanced(by: lock.withLock { reportedTimeOffset }) }
    var minimumResolution: Duration { clock.minimumResolution }
    var sleepers: Int { lock.withLock { pending } }

    func advanceNowWithoutWakingSleepers(by duration: Duration) {
        lock.withLock { reportedTimeOffset += duration }
    }

    func sleep(until deadline: TestClock<Duration>.Instant, tolerance: Duration?) async throws {
        let offset = lock.withLock {
            pending += 1
            return reportedTimeOffset
        }
        defer { lock.withLock { pending -= 1 } }
        try await clock.sleep(until: deadline.advanced(by: wakeDelay - offset), tolerance: tolerance)
    }
}
