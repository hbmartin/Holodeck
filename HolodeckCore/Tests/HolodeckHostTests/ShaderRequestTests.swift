import Foundation
import XCTest
import MetalShaderRuntime
@testable import HolodeckCatalog
@testable import HolodeckRequestModel
@testable import HolodeckHost
import HolodeckViewer
import HolodeckTestSupport

@MainActor
final class ShaderRequestTests: XCTestCase {
    private func context() throws -> ShaderRequestContext {
        let png = try RequestScreenshot.encode(pixels: Data([128, 64, 32, 255]), width: 1, height: 1, bytesPerRow: 4)
        return .init(shader: TestCatalog.initialShader, screenshot: png, animationTime: 3.25, width: 1920, height: 1080)
    }
    #if os(macOS)
    func testBundledRequestWorkerRemainsAvailable() throws {
        let script = try XCTUnwrap(RequestWorkerProcess.bundledScript)
        let bytes = try Data(contentsOf: script)
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("def main("))
    }
    #endif

    func testCapturedContextPreservesExactSourceAndRejectsTampering() throws {
        let original = try context()
        var request = ShaderRequest(prompt: "Make it warmer", context: original)
        try request.validate()
        let restored = try JSONDecoder().decode(ShaderRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(restored.context, original)
        request.context?.source += "changed"
        XCTAssertThrowsError(try request.validate())
        request.context = original; request.context?.screenshot = Data("not an image".utf8)
        XCTAssertThrowsError(try request.validate())
        request.context = original; request.context?.animationTime = .nan
        XCTAssertThrowsError(try request.validate())
        request.context = original; request.context?.colors = [[.infinity, 0, 0]]
        XCTAssertThrowsError(try request.validate())
    }
    func testPerformanceEvidenceMustMatchCapturedVersionAndContinuousSlowdown() throws {
        let context = try context()
        var request = ShaderRequest(purpose: .performance, origin: .automatic, prompt: "Optimize", context: context,
            performance: .init(framesPerSecond: Array(repeating: 24, count: 10), gpuMilliseconds: [35], device: "Apple TV", sourceHash: context.sourceHash))
        try request.validate()
        request.performance?.sourceHash = String(repeating: "0", count: 64)
        XCTAssertThrowsError(try request.validate())
        request.performance?.sourceHash = context.sourceHash; request.performance?.framesPerSecond[5] = 27
        XCTAssertThrowsError(try request.validate())
    }
    func testDisplayCadenceTargetsAndHealthyPlaybackAt24And25FPS() throws {
        XCTAssertEqual(ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: 24), 24)
        XCTAssertEqual(ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: 50), 25)
        XCTAssertEqual(ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: 60), 30)
        XCTAssertEqual(ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: 120), 30)
        for target in [24.0, 25.0, 30.0] {
            var healthy = ShaderPerformanceMonitor(); healthy.reset(at: 0); healthy.setTargetFramesPerSecond(target, at: 0)
            let display = target * 2
            for tick in 0...Int(display * 16) {
                XCTAssertNil(healthy.observe(at: Double(tick) / display, deliveredFrames: tick % 2 == 0 ? 1 : 0), "Healthy \\(target) fps triggered optimization")
            }
            var slow = ShaderPerformanceMonitor(); slow.reset(at: 0); slow.setTargetFramesPerSecond(target, at: 0)
            let fps = floor(target * 0.7)
            var evidence: (fps: [Double], gpu: [Double])?
            for tick in 0...Int(display * 16) {
                let frames = Int(Double(tick + 1) * fps / display) - Int(Double(tick) * fps / display)
                if let value = slow.observe(at: Double(tick) / display, deliveredFrames: frames) { evidence = value; break }
            }
            XCTAssertEqual(evidence?.fps.count, 10)
            XCTAssertTrue(evidence!.fps.allSatisfy { $0 < target * 0.9 })
            slow.setTargetFramesPerSecond(target == 24 ? 25 : 24, at: 20)
            XCTAssertNil(slow.observe(at: 21, deliveredFrames: 0))
        }
    }
    func testPerformanceEvidenceDecodesOldPayloadAndValidatesAttainableTarget() throws {
        let context = try context()
        let old = PerformanceEvidence(framesPerSecond: Array(repeating: 24, count: 10), gpuMilliseconds: [], device: "TV", sourceHash: context.sourceHash)
        let decoded = try JSONDecoder().decode(PerformanceEvidence.self, from: JSONEncoder().encode(old))
        XCTAssertNil(decoded.targetFramesPerSecond)
        var request = ShaderRequest(purpose: .performance, origin: .automatic, prompt: "Optimize", context: context, performance: decoded)
        try request.validate()
        request.performance?.targetFramesPerSecond = 24
        XCTAssertThrowsError(try request.validate())
        request.performance?.framesPerSecond = Array(repeating: 20, count: 10)
        try request.validate()
        request.performance?.targetFramesPerSecond = .nan
        XCTAssertThrowsError(try request.validate())
    }
    func testNativeTVPolicyAndDeliveredFramesWarmupAndThreshold() {
        XCTAssertEqual(RenderingPolicy.tv.framesPerSecond, 30)
        XCTAssertFalse(RenderingPolicy.tv.adaptiveResolution)
        var monitor = ShaderPerformanceMonitor(); monitor.reset(at: 0)
        for second in 0..<2 {
            for frame in 0..<20 { XCTAssertNil(monitor.presented(at: Double(second) + Double(frame) / 20)) }
        }
        var result: (fps: [Double], gpu: [Double])?
        // Exactly twenty delivered frames in each one-second display window.
        for tick in 120...720 {
            let value = monitor.observe(at: Double(tick) / 60, deliveredFrames: tick % 3 == 0 ? 1 : 0, gpuMilliseconds: 35)
            if let value { result = value; break }
        }
        XCTAssertEqual(result?.fps.count, 10)
        XCTAssertTrue(result?.fps.allSatisfy { $0 < 27 } == true)
        XCTAssertTrue(result?.gpu.allSatisfy { abs($0 - 35) < 0.001 } == true)
    }
    func testHealthyWindowAndActivityResetBreakSlowStreakAndZeroFramesTrigger() {
        var monitor = ShaderPerformanceMonitor(); monitor.reset(at: 0)
        for tick in 120..<420 { XCTAssertNil(monitor.observe(at: Double(tick) / 60, deliveredFrames: tick % 3 == 0 ? 1 : 0)) }
        for tick in 420..<540 { XCTAssertNil(monitor.observe(at: Double(tick) / 60, deliveredFrames: tick % 2 == 0 ? 1 : 0)) }
        for tick in 540..<900 { XCTAssertNil(monitor.observe(at: Double(tick) / 60, deliveredFrames: 0)) }
        monitor.reset(at: 15)
        var result: (fps: [Double], gpu: [Double])?
        for tick in 900...1620 {
            if let value = monitor.observe(at: Double(tick) / 60, deliveredFrames: 0) { result = value; break }
        }
        XCTAssertEqual(result?.fps, Array(repeating: 0, count: 10))
    }
    func testManualPriorityFIFOAndParkedJobs() throws {
        let context = try context()
        func job(_ origin: ShaderRequest.Origin, _ time: Double, stage: ShaderRequestStatus.Stage = .queued) -> ShaderRequestStatus {
            var result = ShaderRequestStatus(request: .init(purpose: .performance, origin: origin, prompt: "Optimize", context: context), deviceID: "TV", date: Date(timeIntervalSince1970: time))
            result.stage = stage; return result
        }
        let auto = job(.automatic, 1), manual = job(.manual, 3), retry = job(.manual, 2)
        let parked = job(.manual, 0, stage: .awaitingClarification)
        XCTAssertEqual(ShaderRequestScheduling.next(in: [auto, manual, retry, parked]), retry.id)
        XCTAssertEqual(ShaderRequestScheduling.next(in: [auto, manual, parked]), manual.id)
        XCTAssertEqual(ShaderRequestScheduling.next(in: [auto, manual], recoveringID: auto.id), auto.id)
        XCTAssertNil(ShaderRequestScheduling.next(in: [parked]))
        XCTAssertFalse(auto.blocksBrowsing)
        XCTAssertTrue(ShaderRequestStatus(request: .init(prompt: "Edit", context: context), deviceID: "TV").blocksBrowsing)
    }
    #if os(macOS)
    func testNativeSubprocessStreamsProgressBeforeExitAndPublicationHandshake() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("bridge.py")
        try Data("""
        import contextlib, json, os, sys
        with contextlib.suppress(PermissionError): os.setsid()
        print(json.dumps({'event':'stage', 'stage':'validating', 'message':'live progress'}), flush=True)
        print(json.dumps({'event':'preparePublication'}), flush=True)
        assert json.loads(sys.stdin.readline())['ok']
        print(json.dumps({'event':'preflight'}), flush=True)
        """.utf8).write(to: script)
        let worker = RequestWorkerProcess(script: script)
        let timeout = Task.detached { do { try await Task.sleep(for: .seconds(5)); worker.stop() } catch {} }
        defer { timeout.cancel() }
        var events: [String] = []
        for try await event in worker.run(mode: "preflight", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {
            events.append(event.event)
            if event.event == "stage" { XCTAssertTrue(worker.process.isRunning) }
            if event.event == "preparePublication" { try worker.reply(true) }
        }
        XCTAssertEqual(events, ["stage", "preparePublication", "preflight"])
    }

    func testConfiguredRealCodexPublicationAndActivation() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOLODECK_REQUEST_FIXTURE_CONFIG"] else {
            throw XCTSkip("Set HOLODECK_REQUEST_FIXTURE_CONFIG to a disposable checkout/remote with explicit model settings.")
        }
        let configuration = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        // The opt-in fixture must use a local bare remote, never the user's hosted origin.
        let git = Process(), pipe = Pipe()
        git.executableURL = URL(fileURLWithPath: configuration.git); git.currentDirectoryURL = URL(fileURLWithPath: configuration.repository)
        git.arguments = ["remote", "get-url", "origin"]; git.standardOutput = pipe
        try git.run(); let remote = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines); git.waitUntilExit()
        guard remote.hasPrefix("/"), remote.hasSuffix(".git"), configuration.repository.hasPrefix("/tmp/") else {
            throw ShaderRequestError.unavailable("Live test requires a /tmp checkout and local .git origin.")
        }
        let root = URL(fileURLWithPath: path).deletingLastPathComponent()
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("publication"))
        let baseline = try await catalog.reload(from: URL(fileURLWithPath: configuration.repository)).catalog
        let shader = try XCTUnwrap(baseline.shaders.first { $0.id == "plasma" })
        let generator = ShaderPreviewGenerator(directory: root.appendingPathComponent("captured-preview"))
        let screenshot = try await generator.preview(source: shader.source, colors: shader.colors.map { [$0.x, $0.y, $0.z] })
        XCTAssertNil(screenshot.diagnostic)
        let service = ShaderRequestService(catalog: catalog, directory: root.appendingPathComponent("requests"))
        try await service.start(configuration: .init())
        try await service.verify(configuration: configuration)
        let request = ShaderRequest(prompt: "Edit the existing plasma shader to use a distinctly warm orange, red and golden palette instead of cyan, blue, violet and magenta. Keep its existing ID, flowing composition, detail and real-time motion. Keep its existing metadata and discovery labels. This request is an explicit edit, not a new shader.",
            context: .init(shader: shader, screenshot: screenshot.png, animationTime: 3, width: 1920, height: 1080))
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "live-fixture-TV")
        let deadline = Date().addingTimeInterval(900)
        var status: ShaderRequestStatus?
        while Date() < deadline {
            status = await service.allJobs().first { $0.id == request.id }
            if status?.stage == .awaitingActivation || status?.stage.terminal == true { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let status, status.stage == .awaitingActivation, let result = status.result else {
            await service.suspend()
            return XCTFail("Live worker did not publish: \(status?.message ?? "timeout"); retained evidence in \(root.path)")
        }
        XCTAssertEqual(result.shaderID, shader.id); XCTAssertEqual(result.outputKind, .edited); XCTAssertTrue(result.changed)
        XCTAssertNotEqual(result.deliveredSourceHash, shader.sourceHash)
        let publication = try await catalog.cached()
        XCTAssertEqual(publication?.shaders.first { $0.id == result.shaderID }?.sourceHash, result.deliveredSourceHash)
        _ = try await service.control(operation: "requestActivated", payload: .init(requestID: request.id, sourceHash: result.deliveredSourceHash), deviceID: "live-fixture-TV")
        let finished = await service.allJobs().first { $0.id == request.id }
        XCTAssertEqual(finished?.stage, ShaderRequestStatus.Stage.completed)
        print("Live Codex request \(request.id): \(result.commitSHA ?? "no commit"), retained evidence: \(root.path)")
    }

    private func service(_ directory: URL) async throws -> ShaderRequestService {
        let result = ShaderRequestService(catalog: DirectoryCatalog(directory: directory.appendingPathComponent("catalog")), directory: directory)
        await result.suspend() // Acceptance/queue tests do not launch a command fixture.
        try await result.start(configuration: .init(model: "explicit-model", enabled: true))
        return result
    }
    func testDurableIdempotencyOwnershipQueuedCancellationAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let service = try await service(root)
        let request = ShaderRequest(prompt: "Edit the current scene", context: try context())
        let accepted = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        XCTAssertEqual(accepted.jobs.count, 1)
        let duplicate = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        XCTAssertEqual(duplicate.jobs.first?.id, request.id)
        var altered = request; altered.prompt = "A different request reusing the UUID"
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: altered), deviceID: "TV-A"); XCTFail("Changed duplicate payload accepted") }
        catch ShaderRequestError.invalidRequest {}
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-B"); XCTFail("Cross-device ID accepted") }
        catch ShaderRequestError.notFound {}
        let hidden = try await service.control(operation: "requestStatus", payload: .init(requestID: request.id), deviceID: "TV-B")
        XCTAssertTrue(hidden.jobs.isEmpty)
        let restarted = try await self.service(root)
        let restored = try await restarted.control(operation: "requestStatus", payload: .init(requestID: request.id), deviceID: "TV-A")
        XCTAssertEqual(restored.jobs.first?.stage, .queued)
        let bytes = try Data(contentsOf: root.appendingPathComponent(request.id.uuidString).appendingPathComponent("request.json"))
        XCTAssertEqual(try JSONDecoder().decode(ShaderRequest.self, from: bytes).context?.source, request.context?.source)
        try await restarted.cancelQueued(request.id)
        let cancelled = try await restarted.control(operation: "requestStatus", payload: .init(requestID: request.id), deviceID: "TV-A")
        XCTAssertEqual(cancelled.jobs.first?.stage, .cancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(request.id.uuidString).path))
        try await restarted.deleteFinished(request.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(request.id.uuidString).path))
    }
    func testPhotoIsStoredApartFromTheRequestAndRemovedOnceItIsCancelledOrRevoked() async throws {
        for revokes in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            let service = try await service(root)
            let context = try context(), photo = try RequestPhoto.encode(context.screenshot)
            let request = ShaderRequest(prompt: "Like this drawing", context: context, photo: photo)
            let accepted = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
            XCTAssertEqual(accepted.jobs.map(\.id), [request.id])
            XCTAssertNil(accepted.jobs.first?.request.photo, "Status replies repeat every two seconds")
            let folder = root.appendingPathComponent(request.id.uuidString), file = folder.appendingPathComponent("photo.jpg")
            func exists() -> Bool { FileManager.default.fileExists(atPath: file.path) }
            XCTAssertEqual(try Data(contentsOf: file), photo)
            for saved in [folder.appendingPathComponent("request.json"), root.appendingPathComponent("journal.json")] {
                XCTAssertFalse(String(decoding: try Data(contentsOf: saved), as: UTF8.self).contains("\"photo\""), saved.lastPathComponent)
            }

            let duplicate = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
            XCTAssertEqual(duplicate.jobs.first?.id, request.id)
            for other in [nil, photo + Data([0])] {
                var altered = request; altered.photo = other
                do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: altered), deviceID: "TV-A"); XCTFail("Changed photo accepted") }
                catch ShaderRequestError.invalidRequest {}
            }

            let restarted = try await self.service(root)
            XCTAssertTrue(exists(), "An unfinished request keeps its photo")
            if revokes { try await restarted.revoke("TV-A") } else { try await restarted.cancelQueued(request.id) }
            try await waitFor { !exists() }
            if !revokes {
                let late = try await restarted.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
                XCTAssertEqual(late.jobs.first?.stage, .cancelled, "A late retry still matches")
                XCTAssertFalse(exists())

                // Deleting the request frees its ID, so the next one's photo must also be removed.
                try await restarted.deleteFinished(request.id)
                _ = try await restarted.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
                XCTAssertTrue(exists())
                try await restarted.cancelQueued(request.id)
                try await waitFor { !exists() }
            }

            // The Mac app can quit before it removes the photo.
            try photo.write(to: file)
            let relaunched = try await self.service(root)
            await relaunched.activateScheduling()
            try await waitFor { !exists() }
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("request.json").path))
        }
    }
    func testInterruptedSubmissionCannotAttachAnOrphanPhotoToANewRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let request = ShaderRequest(prompt: "Make it warmer", context: try context())
        let job = root.appendingPathComponent(request.id.uuidString)
        let file = job.appendingPathComponent("photo.jpg")
        let photo = try RequestPhoto.encode(XCTUnwrap(request.context).screenshot)
        // The process died after replacing both files but before committing the journal.
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: job.appendingPathComponent("request.json"))
        try photo.write(to: file)
        let host = try await service(root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // Exercise the admission guard independently of the startup sweep.
        try photo.write(to: file)
        for _ in 0..<2 {
            _ = try await host.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testOrphanPhotoNeededForStorageRecoverySurvivesUntilVerification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let job = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let file = job.appendingPathComponent("photo.jpg")
        let photo = try RequestPhoto.encode(context().screenshot)
        try photo.write(to: file)
        let fault = RequestPersistence.Fault(id: UUID(), generation: 1, operation: "requestSubmit",
            paths: [file.path], primary: "Interrupted rollback", expected: [file.path: CatalogHash.sha256(photo)])
        try JSONEncoder().encode(fault).write(to: root.appendingPathComponent("storage-recovery.json"))

        let host = try await service(root)
        XCTAssertEqual(try Data(contentsOf: file), photo)
        try await host.retryReconciliation()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testLateRetriesCheckPhotoIdentityAfterCleanupAndRestart() async throws {
        let context = try context()
        let photo = try RequestPhoto.encode(context.screenshot)
        for original in [nil, photo] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            let host = try await service(root)
            let request = ShaderRequest(prompt: "Like this", context: context, photo: original)
            _ = try await host.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
            try await host.cancelQueued(request.id)
            let file = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("photo.jpg")
            try await waitFor { !FileManager.default.fileExists(atPath: file.path) }
            let restarted = try await service(root)
            for candidate in [nil, photo, photo + Data([0])] {
                var retry = request
                retry.photo = candidate
                do {
                    let reply = try await restarted.control(operation: "requestSubmit", payload: .init(request: retry), deviceID: "TV-A")
                    XCTAssertTrue(candidate == original)
                    XCTAssertEqual(reply.jobs.first?.stage, .cancelled)
                } catch ShaderRequestError.invalidRequest {
                    XCTAssertTrue(candidate != original)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    func testARetryCannotAddAPhotoToAnAcceptedRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let service = try await service(root)
        let context = try context()
        var request = ShaderRequest(prompt: "Make it warmer", context: context)
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        request.photo = try RequestPhoto.encode(context.screenshot)
        do {
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
            XCTFail("Added photo accepted")
        } catch ShaderRequestError.invalidRequest {}
    }
    func testWorkerReadsThePhotoBeforeAFailureRemovesIt() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import json, sys
        from pathlib import Path
        if sys.argv[1]=='discard': print(json.dumps(dict(event='discarded')),flush=True); raise SystemExit(0)
        job=Path(sys.argv[3])
        (job/'photo-seen').write_bytes((job/'photo.jpg').read_bytes())
        print(json.dumps(dict(event='failure',message='Fixture failure')),flush=True); raise SystemExit(1)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script)
        let context = try context(), photo = try RequestPhoto.encode(context.screenshot)
        let request = ShaderRequest(prompt: "Like this drawing", context: context, photo: photo)
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        let job = root.appendingPathComponent(request.id.uuidString)
        await service.resume()
        try await waitFor { await service.allJobs().first?.stage == .failed }
        try await waitFor { !FileManager.default.fileExists(atPath: job.appendingPathComponent("photo.jpg").path) }
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("photo-seen")), photo)
    }
    func testInterruptedActiveJobRecoversBeforeQueuedJobsAndCannotBeCancelled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let service = try await service(root), context = try context()
        let request = ShaderRequest(prompt: "Interrupted", context: context)
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        let restarted = try await self.service(root)
        let restored = await restarted.allJobs()
        XCTAssertEqual(restored.first?.stage, .repairing)
        XCTAssertEqual(ShaderRequestScheduling.next(in: restored, recoveringID: request.id), request.id)
        do { try await restarted.cancelQueued(request.id); XCTFail("Interrupted running job was cancellable") }
        catch ShaderRequestError.unavailable {}
    }

    private func recoveryFixture() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("worker.py")
        try """
        import contextlib, json, os, signal, subprocess, sys, time
        from pathlib import Path
        with contextlib.suppress(PermissionError): os.setsid()
        mode=sys.argv[1]; job=Path(sys.argv[3])
        def emit(event, **data): print(json.dumps(dict(event=event, **data)), flush=True)
        if mode=='preflight': emit('preflight'); raise SystemExit(0)
        if mode=='discard':
            (job/'cleanup-started').touch()
            while (job/'hold-cleanup').exists(): time.sleep(.005)
            if (job/'fail-cleanup').exists(): emit('failure',message='Fixture cleanup unavailable'); raise SystemExit(1)
            (job/'owned-patch').unlink(missing_ok=True)
            if (job/'hold-descendant').exists():
                subprocess.Popen([sys.executable,'-c',"import sys,time; from pathlib import Path; gate=Path(sys.argv[1]); Path(sys.argv[2]).touch(); exec('while gate.exists(): time.sleep(.005)'); print('descendant stderr drained',file=sys.stderr,flush=True)",str(job/'hold-descendant'),str(job/'descendant-started')],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL)
                while not (job/'descendant-started').exists(): time.sleep(.005)
                (job/'cleanup-parent-finished').touch()
            emit('discarded'); raise SystemExit(0)
        def stop(*args):
            (job/'stopping').touch()
            while (job/'hold-exit').exists(): time.sleep(.005)
            raise SystemExit(1)
        signal.signal(signal.SIGTERM, stop)
        (job/'worker-started').touch()
        count=job/'worker-count'
        count.write_text(str(int(count.read_text())+1 if count.exists() else 1))
        emit('stage',stage='implementing',message='Fixture running')
        while True: time.sleep(.005)
        """.write(to: script, atomically: true, encoding: .utf8)
        return (root, script)
    }
    private func recoveryService(_ root: URL, script: URL, enabled: Bool = true) async throws -> ShaderRequestService {
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend()
        try await service.start(configuration: .init(repository: root.path, model: "fixture", enabled: enabled))
        return service
    }
    private func waitFor(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { XCTFail("Fixture transition timed out", file: file, line: line); throw ShaderRequestError.unavailable("Test backstop") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func testRevokedRecoveredRepairCleansBeforeOtherJobsAndPersistsTerminalOutcome() async throws {
        let (root, script) = try recoveryFixture()
        let initial = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Recovered", context: try context())
        let second = ShaderRequest(prompt: "Next", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV-A")
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "TV-B")
        try JSONEncoder().encode(first.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        let recovered = try await recoveryService(root, script: script)
        let job = root.appendingPathComponent(first.id.uuidString)
        try Data().write(to: job.appendingPathComponent("hold-cleanup"))
        try Data().write(to: job.appendingPathComponent("owned-patch"))
        try await recovered.revoke("TV-A")
        // Restart before cleanup to exercise the durable pending-cleanup field.
        let restarted = try await recoveryService(root, script: script, enabled: false)
        await restarted.resume()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path) }
        let waiting = await restarted.allJobs()
        XCTAssertEqual(waiting.first { $0.id == second.id }?.stage, .queued)
        XCTAssertEqual(waiting.first { $0.id == first.id }?.stage, .failed)
        try FileManager.default.removeItem(at: job.appendingPathComponent("hold-cleanup"))
        try await waitFor { !(await restarted.hasPendingCleanup()) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("owned-patch").path))
        try await restarted.cancelQueued(second.id)
        try await restarted.disable() // All persisted states now permit setup changes.
        let again = try await recoveryService(root, script: script, enabled: false)
        let durable = await again.allJobs()
        XCTAssertEqual(durable.first { $0.id == first.id }?.stage, .failed)
        XCTAssertEqual(durable.first { $0.id == second.id }?.stage, .cancelled)
    }
    func testRevokeDuringSuspendedProcessTeardownWaitsForExitAndCleanup() async throws {
        let (root, script) = try recoveryFixture()
        let service = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Running", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV-A")
        let job = root.appendingPathComponent(first.id.uuidString)
        try Data().write(to: job.appendingPathComponent("hold-exit"))
        try Data().write(to: job.appendingPathComponent("hold-cleanup"))
        await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("worker-started").path) }
        try await service.revoke("TV-A")
        // Revocation stops matching work. Witness its signal handler before
        // suspending so this test covers suspension during owned teardown.
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("stopping").path) }
        await service.suspend()
        let second = ShaderRequest(prompt: "Queued", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "TV-B")
        await service.resume()
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        try FileManager.default.removeItem(at: job.appendingPathComponent("hold-exit"))
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path) }
        let statuses = await service.allJobs()
        XCTAssertEqual(statuses.first { $0.id == second.id }?.stage, .queued)
        try await service.cancelQueued(second.id)
        try FileManager.default.removeItem(at: job.appendingPathComponent("hold-cleanup"))
        try await waitFor { !(await service.hasPendingCleanup()) }
        try await waitFor { await service.canDisableRequests() }
        try await service.disable()
    }
    func testCleanupFailureBlocksReadinessAndRestartRetriesIt() async throws {
        let (root, script) = try recoveryFixture()
        let initial = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Interrupted", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        let service = try await recoveryService(root, script: script)
        let job = root.appendingPathComponent(request.id.uuidString)
        try Data().write(to: job.appendingPathComponent("fail-cleanup"))
        try await service.revoke("TV-A"); await service.resume()
        try await waitFor { await service.allJobs().first?.message.contains("Cleanup failed") == true }
        let failed = await service.allJobs().first
        XCTAssertEqual(failed?.stage, .failed)
        XCTAssertFalse(failed?.blocksBrowsing ?? true)
        let pendingCleanup = await service.hasPendingCleanup()
        XCTAssertTrue(pendingCleanup)
        let reply = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV-B")
        XCTAssertFalse(reply.enabled)
        do { try await service.disable(); XCTFail("Enabled setup while owned cleanup was incomplete") } catch ShaderRequestError.unavailable {}
        await service.suspend()
        try FileManager.default.removeItem(at: job.appendingPathComponent("fail-cleanup"))
        let restarted = try await recoveryService(root, script: script, enabled: false)
        await restarted.resume()
        try await waitFor { !(await restarted.hasPendingCleanup()) }
        try await waitFor { await restarted.canDisableRequests() }
        try await restarted.disable()
    }

    func testPreferredBlockingRequestSelectsLowestEligibleIDUnlessOwnerIsEligible() throws {
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000011"))
        let second = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000022"))
        let ineligible = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        for eligible in [[second, first], [first, second]] {
            XCTAssertEqual(ShaderRequestScheduling.preferredBlockingRequest(in: eligible, recoveringID: nil), first)
            XCTAssertEqual(ShaderRequestScheduling.preferredBlockingRequest(in: eligible, recoveringID: second), second)
            XCTAssertEqual(ShaderRequestScheduling.preferredBlockingRequest(in: eligible, recoveringID: ineligible), first)
        }
        XCTAssertNil(ShaderRequestScheduling.preferredBlockingRequest(in: [], recoveringID: second))
    }

    func testPublicationSelectsLowestRevocationCheckoutBlocker() async throws {
        let (root, script) = try recoveryFixture()
        let initial = try await recoveryService(root, script: script)
        addTeardownBlock { await initial.suspend() }
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000011"))
        let second = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000022"))
        for id in [first, second] {
            let request = ShaderRequest(id: id, prompt: "Interrupted request", context: try context())
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: id.uuidString)
        }
        let journal = root.appendingPathComponent("journal.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        for index in rows.indices {
            var status = try XCTUnwrap(rows[index]["status"] as? [String: Any])
            status["stage"] = "repairing"
            rows[index]["status"] = status
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: journal)
        let service = try await recoveryService(root, script: script)
        addTeardownBlock { await service.suspend() }
        await service.registerRevocationCoordinator(id: UUID()) {}
        await service.resume()
        let publication = Task { try await service.ensurePublication() }
        defer { publication.cancel() }
        let failure = try await recoveryFailure(publication)
        XCTAssertTrue(failure.message.contains("TV revocation must settle its owned checkout"))
        XCTAssertTrue(failure.message.contains(first.uuidString))
        XCTAssertFalse(failure.message.contains(second.uuidString))
    }

    func testLateReplyAfterExitIsAnErrorRatherThanSIGPIPE() async throws {
        let (root, _) = try recoveryFixture()
        let script = root.appendingPathComponent("late-reply.py")
        try """
        import contextlib, json, os, sys
        with contextlib.suppress(PermissionError): os.setsid()
        print(json.dumps({'event':'preparePublication'}),flush=True)
        sys.stdin.readline()
        """.write(to: script, atomically: true, encoding: .utf8)
        let worker = RequestWorkerProcess(script: script)
        var iterator = worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("late")).makeAsyncIterator()
        let event = try await iterator.next()
        XCTAssertEqual(event?.event, "preparePublication")
        worker.beforeReplyWrite = {
            worker.process.terminate()
            worker.process.waitUntilExit()
        }
        XCTAssertThrowsError(try worker.reply(true))
        worker.beforeReplyWrite = nil
        worker.stop(); try await worker.waitForExit()
    }

    func testCleanupRetainsSchedulingSlotUntilDescendantExitAndStderrDrain() async throws {
        let (root, script) = try recoveryFixture()
        let initial = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Cleanup", context: try context())
        let next = ShaderRequest(prompt: "Next", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV-A")
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "TV-B")
        try JSONEncoder().encode(first.id).write(to: root.appendingPathComponent("active.json"))
        let service = try await recoveryService(root, script: script)
        let job = root.appendingPathComponent(first.id.uuidString)
        addTeardownBlock { try? await service.detachCheckout(.request(first.id)) }
        try Data().write(to: job.appendingPathComponent("hold-descendant"))
        try await service.revoke("TV-A"); await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-parent-finished").path) }
        let pending = await service.hasPendingCleanup()
        XCTAssertTrue(pending)
        let waiting = await service.allJobs()
        XCTAssertEqual(waiting.first { $0.id == next.id }?.stage, .queued)
        try FileManager.default.removeItem(at: job.appendingPathComponent("hold-descendant"))
        try await waitFor { !(await service.hasPendingCleanup()) }
        XCTAssertTrue(try String(contentsOf: job.appendingPathComponent("worker-stderr.log"), encoding: .utf8).contains("descendant stderr drained"))
        try await service.detachCheckout(.request(next.id))
    }

    func testStoppingWorkerEscalatesWhileDescendantHoldsOutputPipe() async throws {
        let (root, _) = try recoveryFixture()
        let script = root.appendingPathComponent("held-pipe.py"), job = root.appendingPathComponent("held-pipe")
        try """
        import contextlib, json, os, signal, subprocess, sys, time
        from pathlib import Path
        with contextlib.suppress(PermissionError): os.setsid()
        job=Path(sys.argv[3])
        subprocess.Popen([sys.executable,'-c',"import signal,sys,time; from pathlib import Path; signal.signal(signal.SIGTERM,signal.SIG_IGN); Path(sys.argv[1]).touch(); time.sleep(60)",str(job/'child-started')])
        while not (job/'child-started').exists(): time.sleep(.005)
        print(json.dumps({'event':'stage','stage':'implementing'}),flush=True)
        while True: time.sleep(.005)
        """.write(to: script, atomically: true, encoding: .utf8)
        let worker = RequestWorkerProcess(script: script)
        addTeardownBlock { worker.stop(); try await worker.waitForExit() }
        var iterator = worker.run(mode: "run", configuration: .init(repository: root.path), directory: job).makeAsyncIterator()
        let event = try await iterator.next()
        XCTAssertEqual(event?.stage, "implementing")
        worker.stop()
        do { _ = try await iterator.next(); XCTFail("Stopped worker succeeded") } catch {}
        try await worker.waitForExit()
    }

    func testQuickResumeRetainsInterruptedExecutionAndDetachPreservesFiles() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Suspend", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let job = root.appendingPathComponent(request.id.uuidString)
        try Data().write(to: job.appendingPathComponent("hold-exit"))
        try Data("retained".utf8).write(to: job.appendingPathComponent("owned-patch"))
        await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("worker-started").path) }
        let operation = try XCTUnwrap(RequestWorkerOperation.read(in: job))
        await service.suspend()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("stopping").path) }
        await service.resume()
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        try FileManager.default.removeItem(at: job.appendingPathComponent("hold-exit"))
        try await waitFor { (try? String(contentsOf: job.appendingPathComponent("worker-count"), encoding: .utf8)) == "2" }
        XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.id, operation.id)
        XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.phase, .initial)
        let jobs = await service.allJobs()
        XCTAssertFalse(jobs.first!.stage.terminal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        try await service.detachCheckout(.request(request.id))
        let config = await service.configurationValue(), detached = await service.allJobs()
        XCTAssertFalse(config.enabled); XCTAssertEqual(detached.first?.stage, .failed)
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("owned-patch"), encoding: .utf8), "retained")
    }

    private func initializeRecoveryGit(_ root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["init", "--quiet", root.path]; try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return root.appendingPathComponent(".git")
    }

    func testCleanupRetryRequiresOriginalPathAndValidatesOwnership() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Recover", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        let service = try await recoveryService(root, script: script)
        let job = root.appendingPathComponent(request.id.uuidString)
        try Data().write(to: job.appendingPathComponent("fail-cleanup"))
        try await service.revoke("TV"); await service.resume()
        try await waitFor { await service.recoveryStatuses().first?.message.contains("Fixture cleanup") == true }
        let wrong = root.appendingPathComponent("wrong-checkout"), moved = root.appendingPathComponent("moved-checkout")
        _ = try initializeRecoveryGit(wrong)
        do { try await service.retryCleanup(request.id, repository: wrong.path, python: "/usr/bin/python3", git: "/usr/bin/git"); XCTFail("Foreign checkout accepted") }
        catch ShaderRequestError.unavailable {}
        let gitdir = try initializeRecoveryGit(moved)
        try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": job.path])
            .write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
        try Data("preserved".utf8).write(to: moved.appendingPathComponent("unrelated"))
        try FileManager.default.removeItem(at: job.appendingPathComponent("fail-cleanup"))
        do { try await service.retryCleanup(request.id, repository: moved.path, python: "/usr/bin/python3", git: "/usr/bin/git"); XCTFail("Moved checkout accepted") }
        catch ShaderRequestError.unavailable {}
        let originalGit = try initializeRecoveryGit(root)
        try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": job.path])
            .write(to: originalGit.appendingPathComponent("holodeck-request-owner.json"))
        try await service.retryCleanup(request.id, repository: root.path, python: "/usr/bin/python3", git: "/usr/bin/git")
        try await waitFor { !(await service.hasPendingCleanup()) }
        let statuses = await service.allJobs()
        XCTAssertEqual(statuses.first?.stage, .failed)
        XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("unrelated"), encoding: .utf8), "preserved")
        try await waitFor { await service.canDisableRequests() }
        try await service.disable()
    }

    func testAllKnownOrphansAreReconciledBeforeOtherJobCleanup() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Orphan", context: try context()), second = ShaderRequest(prompt: "Cleanup", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "A")
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "B")
        try JSONEncoder().encode(second.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        let revoked = try await recoveryService(root, script: script)
        try await revoked.revoke("B")
        try JSONEncoder().encode(first.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        let job = root.appendingPathComponent(first.id.uuidString), orphanScript = root.appendingPathComponent("orphan.py")
        try """
        import contextlib, fcntl, os, sys, time
        from pathlib import Path
        with contextlib.suppress(PermissionError): os.setsid()
        lease=Path(sys.argv[1]).parent/'lease'
        with lease.open('w') as file:
            fcntl.flock(file,fcntl.LOCK_EX)
            (Path(sys.argv[1])/'orphan-ready').touch()
            while True: time.sleep(.01)
        """.write(to: orphanScript, atomically: true, encoding: .utf8)
        let orphan = Process(); orphan.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); orphan.arguments = [orphanScript.path, job.path]
        try orphan.run()
        defer { if orphan.isRunning { orphan.terminate() } }
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("orphan-ready").path) }
        try JSONSerialization.data(withJSONObject: ["pid": orphan.processIdentifier, "script": orphanScript.path, "directory": job.path])
            .write(to: job.appendingPathComponent("process.json"))
        // The cleanup fixture also needs the shared lease; without reconciliation this fails.
        var source = try String(contentsOf: script, encoding: .utf8)
        source = source.replacingOccurrences(of: "if mode=='discard':", with: "if mode=='discard':\n    import fcntl\n    lease=(job.parent/'lease').open('w')\n    fcntl.flock(lease,fcntl.LOCK_EX|fcntl.LOCK_NB)")
        try source.write(to: script, atomically: true, encoding: .utf8)
        let restarted = try await recoveryService(root, script: script)
        await restarted.resume()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("worker-started").path) }
        XCTAssertFalse(orphan.isRunning)
        // The owner resumes before B's cleanup. Revoke and interrupt it to release the slot.
        try await restarted.revoke("A")
        await restarted.suspend(); await restarted.resume()
        try await waitFor { !(await restarted.hasPendingCleanup()) }
        let jobs = await restarted.allJobs()
        XCTAssertEqual(jobs.first { $0.id == second.id }?.stage, .failed)
        try await restarted.detachCheckout(.request(first.id))
    }

    private func requestAuthoringFixture(_ root: URL, includesUnrelated: Bool = false) throws -> URL {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared"), withIntermediateDirectories: true)
        let checkerLock = try XCTUnwrap(NativeShaderToolFixture.lock)
        try Data(contentsOf:checkerLock).write(to:root.appendingPathComponent("shader_checker.lock.json"))
        try Data("COMMON\n".utf8).write(to: root.appendingPathComponent("shared/common.metal"))
        try Data("FRAGMENT\n".utf8).write(to: root.appendingPathComponent("shared/fragment.metal"))
        let ids = includesUnrelated ? ["plasma", "unrelated"] : ["plasma"]
        for id in ids {
            let folder = root.appendingPathComponent("shaders/\(id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var entry = TestCatalog.snapshot.manifest.shaders[0]; entry.id = id
            var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            metadata["shared"] = ["common", "fragment"]
            try JSONSerialization.data(withJSONObject: metadata).write(to: folder.appendingPathComponent("metadata.json"))
            try Data((id == "unrelated" ? "UNRELATED\n" : "BODY\n").utf8).write(to: folder.appendingPathComponent("body.metal"))
        }
        try JSONSerialization.data(withJSONObject: ["shaders": ids, "defaultShaderID": "plasma"]).write(to: root.appendingPathComponent("index.json"))
        return root
    }

    func testRequestTimingsFollowAcceptedTVActivationAndRepairAfterRefresh() async throws {
        let (root, script) = try recoveryFixture()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        try """
        import json, sys, uuid
        from pathlib import Path
        def emit(event, **data): print(json.dumps(dict(event=event, **data)), flush=True)
        job = Path(sys.argv[3])
        repair = job / 'repair.json'
        attempt = json.loads(repair.read_text())['attemptID'] if repair.exists() else 'initial'
        seen = job / 'fixture-attempt'
        replay = seen.exists() and seen.read_text() == attempt
        seen.write_text(attempt)
        emit('timing', timing={'kind':'attempt', 'attempt':attempt, 'replay':replay})
        if not replay:
            span = str(uuid.uuid4())
            emit('timing', timing={'kind':'begin', 'id':span, 'stage':'candidateCompile', 'pass':1})
            emit('timing', timing={'kind':'end', 'id':span, 'seconds':0.125, 'outcome':'completed'})
        emit('preparePublication', requiredPreviewShaderIDs=['plasma'])
        assert json.loads(sys.stdin.readline())['ok']
        emit('result', result={'outputKind':'edited','shaderID':'plasma','changed':True,
            'summary':'Updated plasma','approximations':[],'commitSHA':('a' if attempt=='initial' else 'b')*40})
        """.write(to: script, atomically: true, encoding: .utf8)
        let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in
            try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]])
        }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await service.suspend()
        try await service.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        addTeardownBlock { await service.suspend() }
        let request = ShaderRequest(prompt: "Adjust the palette", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.allJobs().first?.stage == .awaitingActivation }
        var first = await service.requestTimings(for: request.id).makeAsyncIterator()
        let firstHistory = await first.next()
        let initial = try XCTUnwrap(firstHistory?.attempts.first)
        XCTAssertEqual(initial.publish.outcome, .completed)
        XCTAssertEqual(initial.stages.first { $0.name == .candidateCompile }?.interval.elapsed, 0.125)
        XCTAssertNil(initial.activation.outcome)

        _ = try await service.control(operation: "requestDelivery",
            payload: .init(requestID: request.id, answer: UUID().uuidString), deviceID: "TV")
        try await waitFor { await service.allJobs().first?.stage == .awaitingActivation }
        _ = try await service.control(operation: "requestActivated",
            payload: .init(requestID: request.id, diagnostic: "First frame failed"), deviceID: "TV")
        try await waitFor {
            let job = await service.allJobs().first
            return job?.stage == .awaitingActivation && job?.result?.commitSHA == String(repeating: "b", count: 40)
        }
        let result = await service.allJobs().first?.result
        XCTAssertEqual(result?.commitSHA, String(repeating: "b", count: 40))
        let hash = try XCTUnwrap(result?.deliveredSourceHash)
        _ = try await service.control(operation: "requestActivated",
            payload: .init(requestID: request.id, sourceHash: hash), deviceID: "TV")
        _ = try await service.control(operation: "requestActivated",
            payload: .init(requestID: request.id, sourceHash: hash), deviceID: "TV")

        var last = await service.requestTimings(for: request.id).makeAsyncIterator()
        let history = await last.next()
        let attempts = try XCTUnwrap(history?.attempts)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first?.publish.elapsed, initial.publish.elapsed)
        XCTAssertEqual(attempts.first?.stages.filter { $0.name == .deliveryRefresh }.count, 1)
        XCTAssertEqual(attempts.map(\.activation.outcome), [.repairRequested, .activated])
        XCTAssertTrue(attempts.allSatisfy { $0.publish.outcome == .completed && $0.activation.elapsed != nil })
    }

    func testLocalCreationResumesClarificationAndCompletesWithoutTV() async throws {
        let (root, script) = try recoveryFixture()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        try """
        import json, sys
        from pathlib import Path
        def emit(event, **data): print(json.dumps(dict(event=event, **data)), flush=True)
        if sys.argv[1]=='discard': emit('discarded'); raise SystemExit(0)
        job=Path(sys.argv[3])
        request=json.loads((job/'request.json').read_text())
        assert request['intent']=='createNew' and 'context' not in request
        if not (job/'answer.json').exists():
            emit('clarification', question='Which color?', options=['Blue'])
            raise SystemExit(0)
        emit('preparePublication', requiredPreviewShaderIDs=['plasma'])
        assert json.loads(sys.stdin.readline())['ok']
        emit('result', result={'outputKind':'new','shaderID':'plasma','changed':True,'summary':'Created plasma','approximations':[],'commitSHA':'a'*40})
        """.write(to: script, atomically: true, encoding: .utf8)
        let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in
            try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]])
        }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
        let configuration = ShaderRequestConfiguration(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true)
        let first = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await first.suspend()
        try await first.start(configuration: configuration)
        let id = UUID()
        async let submission: Void = first.submitLocalCreation(id: id, prompt: "Create a bright plasma scene", reference: nil)
        try await first.submitLocalCreation(id: id, prompt: "Create a bright plasma scene", reference: nil)
        try await submission
        let accepted = await first.allJobs()
        XCTAssertEqual(accepted.map(\.id), [id])
        XCTAssertTrue(accepted[0].isLocal)
        XCTAssertNil(accepted[0].request.context)
        let remote = try await first.control(operation: "requestStatus", payload: .init(requestID: id), deviceID: "TV")
        XCTAssertTrue(remote.jobs.isEmpty)
        let forged = ShaderRequest(prompt: "Create", context: try context(), intent: .createNew)
        do {
            _ = try await first.control(operation: "requestSubmit", payload: .init(request: forged), deviceID: "TV")
            XCTFail("A TV submitted a Mac creation request")
        } catch ShaderRequestError.invalidRequest {}
        do {
            _ = try await first.control(operation: "requestStatus", payload: .init(requestID: id), deviceID: accepted[0].deviceID)
            XCTFail("A TV used the local owner ID")
        } catch ShaderRequestError.notFound {}
        await first.resume()
        try await waitFor { await first.allJobs().first?.stage == .awaitingClarification }
        try await waitFor { !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")) }
        await first.suspend()

        let restarted = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        try await restarted.start(configuration: configuration)
        let restored = await restarted.allJobs().first
        XCTAssertEqual(restored?.clarification?.question, "Which color?")
        let sequence = try XCTUnwrap(restored?.sequence)
        do {
            try await restarted.answerLocalClarification(id: id, sequence: sequence - 1, answer: "Blue")
            XCTFail("A stale clarification answer was accepted")
        } catch ShaderRequestError.unavailable {}
        try await restarted.answerLocalClarification(id: id, sequence: sequence, answer: "Blue")
        try await waitFor { await restarted.allJobs().first?.stage.terminal == true }

        let finished = await restarted.allJobs().first
        XCTAssertEqual(finished?.stage, .completed, finished?.message ?? "")
        XCTAssertEqual(finished?.result?.outputKind, .new)
        let publication = try await catalog.cached()
        let output = try XCTUnwrap(publication?.shaders.first { $0.id == "plasma" })
        XCTAssertEqual(finished?.result?.deliveredSourceHash, output.sourceHash)
        try await waitFor { await restarted.canDisableRequests() }
    }

    func testMacClarificationCanBeCancelledWithItsDraftAndRejectsOversizeAnswer() async throws {
        let f = try await publicationRecoveryFixture()
        let owner = f.service.retainOwner()
        addTeardownBlock { owner.release(); await f.service.suspend() }
        try """
        import json, sys
        from pathlib import Path
        job = Path(sys.argv[3])
        if sys.argv[1] == 'run':
            assert not (job / 'answer.json').exists()
            draft = job / 'candidate-draft'
            assert not draft.exists(), 'The cancelled draft was dispatched again'
            draft.write_text('parked draft')
            print(json.dumps(dict(event='clarification', question='Which color?')), flush=True)
        else:
            raise AssertionError('Unexpected worker mode: ' + sys.argv[1])
        """.write(to: f.script, atomically: true, encoding: .utf8)

        let id = UUID()
        try await f.service.submitLocalCreation(id: id, prompt: "Create a blue shader", reference: nil)
        await f.service.activateScheduling()
        await f.service.resume()
        try await waitFor { await f.service.allJobs().first?.stage == .awaitingClarification }
        let jobs = await f.service.allJobs()
        let sequence = try XCTUnwrap(jobs.first?.sequence)
        let answer = String(repeating: "é", count: ShaderClarification.answerByteLimit / 2 + 1)
        do {
            try await f.service.answerLocalClarification(id: id, sequence: sequence, answer: answer)
            XCTFail("Accepted an answer over the byte limit")
        } catch ShaderRequestError.unavailable(let message) {
            XCTAssertEqual(message, ShaderClarification.answerLengthMessage)
        }
        try await f.service.cancelLocalClarification(id: id, sequence: sequence)
        do {
            try await f.service.answerLocalClarification(id: id, sequence: sequence, answer: "Blue")
            XCTFail("Accepted an answer after cancellation")
        } catch ShaderRequestError.invalidRequest {}

        let cancelled = await f.service.allJobs().first
        XCTAssertEqual(cancelled?.stage, .cancelled)
        XCTAssertNil(cancelled?.clarification)
        let journal = f.root.appendingPathComponent(id.uuidString)
        XCTAssertEqual(try String(contentsOf: journal.appendingPathComponent("candidate-draft"), encoding: .utf8), "parked draft")
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("answer.json").path))
        try await waitFor { await f.service.canDisableRequests() }

        let nextID = UUID()
        try await f.service.submitLocalCreation(id: nextID, prompt: "Create another shader", reference: nil)
        try await waitFor {
            await f.service.allJobs().contains { $0.id == nextID && $0.stage == .awaitingClarification }
        }
        try await waitFor { !RequestProcessIdentity.evidenceExists(f.root.appendingPathComponent("active.json")) }
        await f.service.suspend()
        let next = await f.service.allJobs().first { $0.id == nextID }
        let nextSequence = try XCTUnwrap(next?.sequence)
        let answerTask = Task { try await f.service.answerLocalClarification(id: nextID, sequence: nextSequence, answer: "Blue") }
        let cancelTask = Task { try await f.service.cancelLocalClarification(id: nextID, sequence: nextSequence) }
        let outcomes = await (answerTask.result, cancelTask.result)
        let stage = await f.service.allJobs().first { $0.id == nextID }?.stage
        switch outcomes {
        case (.success, .failure): XCTAssertEqual(stage, .queued)
        case (.failure, .success): XCTAssertEqual(stage, .cancelled)
        default: XCTFail("Exactly one clarification action should succeed")
        }
    }

    func testInterruptedPreparationDiscardsCandidateWithoutFailingRequest() async throws {
        let (root, script) = try recoveryFixture()
        var source = try String(contentsOf: script, encoding: .utf8)
        source = source.replacingOccurrences(of: "emit('stage',stage='implementing',message='Fixture running')", with: "emit('preparePublication')\nsys.stdin.readline()")
        try source.write(to: script, atomically: true, encoding: .utf8)
        let gate = RequestPreparationGate()
        let generator = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in
            await gate.hold()
            return try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]])
        }
        // Reuse a real authoring fixture and pin preview generation at its suspension point.
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: generator)
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await service.suspend(); try await service.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        let request = ShaderRequest(prompt: "Prepare", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await gate.entered }
        await service.suspend(); await service.resume()
        await gate.release()
        try await waitFor { (try? String(contentsOf: root.appendingPathComponent(request.id.uuidString).appendingPathComponent("worker-count"), encoding: .utf8)) == "2" }
        let jobs = await service.allJobs()
        XCTAssertFalse(jobs.first!.stage.terminal)
        let cleanup = await service.hasPendingCleanup()
        XCTAssertFalse(cleanup)
        try await service.detachCheckout(.request(request.id))
    }

    func testPreviewGateAllowsOnlyUnrelatedWarnings() async throws {
        for requireUnrelated in [false, true] {
            let (root, script) = try recoveryFixture()
            let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"), includesUnrelated: true)
            let required = requireUnrelated ? "['plasma','unrelated']" : "['plasma']"
            try """
            import json, sys
            def emit(event,**data): print(json.dumps(dict(event=event,**data)),flush=True)
            if sys.argv[1]=='discard': emit('discarded'); raise SystemExit(0)
            emit('preparePublication',requiredPreviewShaderIDs=\(required))
            reply=json.loads(sys.stdin.readline())
            if not reply['ok']: emit('failure',message=reply['message']); raise SystemExit(1)
            emit('result',result={'outputKind':'edited','shaderID':'plasma','changed':False,'summary':'Fixture','approximations':[]})
            """.write(to: script, atomically: true, encoding: .utf8)
            let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { source in
                if source.contains("UNRELATED") { throw ShaderCompilationError.missingFunction("fixture unrelated shader") }
                return try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]])
            }
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews), directory: root, workerScript: script)
            await service.suspend(); try await service.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
            let request = ShaderRequest(prompt: "Preview", context: try context())
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            await service.resume()
            try await waitFor { let stage = await service.allJobs().first?.stage; return stage == .awaitingActivation || stage == .failed }
            if requireUnrelated {
                try await waitFor { !(await service.hasPendingCleanup()) }
                let job = await service.allJobs().first
                XCTAssertEqual(job?.stage, .failed); XCTAssertTrue(job?.message.contains("unrelated") == true)
            } else {
                let warnings = await service.publicationStatus()?.warnings ?? []
                XCTAssertEqual(warnings.map(\.shaderID), ["unrelated"])
                try await service.detachCheckout(.request(request.id))
            }
        }
    }

    func testFreshPublicationBootstrapAndDirtyCheckoutRejection() async throws {
        let (root, _) = try recoveryFixture()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("checkout"))
        _ = try initializeRecoveryGit(authoring)
        func git(_ arguments: [String]) throws {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = authoring; process.arguments = arguments
            process.standardOutput = Pipe(); process.standardError = Pipe()
            try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
        }
        try git(["symbolic-ref", "HEAD", "refs/heads/main"])
        try git(["add", "--all"])
        try git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "Bootstrap"])
        let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]]) }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
        let service = ShaderRequestService(catalog: catalog, directory: root.appendingPathComponent("service"))
        try await service.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        try await service.ensurePublication()
        let publication = try await catalog.cached()
        XCTAssertEqual(publication?.shaders.map(\.id), ["plasma"])
        try Data("dirty".utf8).write(to: authoring.appendingPathComponent("shaders/plasma/body.metal"))
        let cold = DirectoryCatalog(directory: root.appendingPathComponent("cold"), previewGenerator: previews)
        let other = ShaderRequestService(catalog: cold, directory: root.appendingPathComponent("other-service"))
        try await other.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        do { try await other.ensurePublication(); XCTFail("Dirty checkout bootstrapped") } catch {}
        XCTAssertEqual(try String(contentsOf: authoring.appendingPathComponent("shaders/plasma/body.metal"), encoding: .utf8), "dirty")
    }

    private func commitFixture(_ authoring: URL) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = authoring
        process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-am", "Fixture update"]
        process.standardOutput = Pipe(); process.standardError = Pipe()
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }

    func testForcedPublicationCoalescesAcrossSuspensionAndPreservesCurrentOnFailure() async throws {
        let (root, _) = try recoveryFixture()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("checkout"))
        _ = try initializeRecoveryGit(authoring)
        for args in [["symbolic-ref", "HEAD", "refs/heads/main"], ["add", "--all"]] {
            let git = Process(); git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.currentDirectoryURL = authoring; git.arguments = args
            try git.run(); git.waitUntilExit(); XCTAssertEqual(git.terminationStatus, 0)
        }
        try commitFixture(authoring)
        let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]]) }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
        let service = ShaderRequestService(catalog: catalog, directory: root.appendingPathComponent("service"))
        try await service.initialize(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        try await service.ensurePublication()
        let first = await service.publicationStatus()
        try Data("CHANGED BODY\n".utf8).write(to: authoring.appendingPathComponent("shaders/plasma/body.metal"))
        try commitFixture(authoring)
        // A cache-only pass may keep the current publication.
        try await service.ensurePublication()
        let cached = await service.publicationStatus()
        XCTAssertEqual(first?.revision, cached?.revision)
        XCTAssertEqual(first?.sequence, cached?.sequence)
        // While suspended, a forced request upgrades the pending cache-only pass.
        await service.suspend()
        let cacheOnly = Task { try await service.ensurePublication() }
        try await waitFor { await service.pendingPublicationWaiterCount == 1 }
        let forced = Task { try await service.ensurePublication(force: true) }
        try await waitFor { await service.pendingPublicationWaiterCount == 2 }
        await service.resume()
        try await cacheOnly.value; try await forced.value
        let rebuilt = await service.publicationStatus()
        XCTAssertNotEqual(first?.revision, rebuilt?.revision)
        XCTAssertEqual(rebuilt?.sequence, (first?.sequence ?? 0) + 1)
        // A failed forced rebuild preserves both durable and served publications.
        try Data("dirty".utf8).write(to: authoring.appendingPathComponent("shaders/plasma/body.metal"))
        do { try await service.ensurePublication(force: true); XCTFail("Dirty forced rebuild accepted") } catch {}
        let retained = try JSONDecoder().decode(CatalogHead.self, from: await catalog.get(.head, limit: CatalogLimits.headBytes))
        let restored = try await catalog.cached()
        XCTAssertEqual(retained.revision, rebuilt?.revision)
        XCTAssertEqual(restored?.publicationRevision, rebuilt?.revision)
        XCTAssertEqual(try String(contentsOf: authoring.appendingPathComponent("shaders/plasma/body.metal"), encoding: .utf8), "dirty")
        _ = try await catalog.reload(from: authoring)
        let obsolete = await service.publicationStatus()
        XCTAssertNil(obsolete, "Manual reload must not inherit the prior service publication's warnings")
    }

    func testStartupRecoversAndCleansBeforeBootstrapThenActivatesOrdinaryJobs() async throws {
        for interrupted in [false, true] {
            let (root, script) = try recoveryFixture()
            let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
            let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]]) }
            let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
            let initial = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
            await initial.suspend(); try await initial.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
            let owner = ShaderRequest(prompt: "Interrupted", context: try context()), queued = ShaderRequest(prompt: "Queued", context: try context())
            if interrupted {
                _ = try await initial.control(operation: "requestSubmit", payload: .init(request: owner), deviceID: "A")
                try JSONEncoder().encode(owner.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
            }
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: queued), deviceID: "B")
            var scriptSource = try String(contentsOf: script, encoding: .utf8)
            scriptSource = scriptSource.replacingOccurrences(of: "if mode=='preflight':", with: """
            with (job.parent/'operation-order').open('a') as log: log.write(mode+':'+job.name+'\\n')
            if mode=='publication':
                emit('preparePublication',requiredPreviewShaderIDs=[])
                reply=json.loads(sys.stdin.readline())
                assert reply['ok'],reply
                emit('publicationReady'); raise SystemExit(0)
            if mode=='run' and job.name=='\(owner.id.uuidString)':
                emit('failure',message='Fixture candidate failed'); raise SystemExit(1)
            if mode=='preflight':
            """)
            try scriptSource.write(to: script, atomically: true, encoding: .utf8)
            let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
            try await service.initialize(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
            try await service.ensurePublication()
            let order = try String(contentsOf: root.appendingPathComponent("operation-order"), encoding: .utf8).split(separator: "\n").map(String.init)
            XCTAssertEqual(order, interrupted ? ["run:" + owner.id.uuidString, "discard:" + owner.id.uuidString, "publication:publication"] : ["publication:publication"])
            let jobs = await service.allJobs()
            XCTAssertEqual(jobs.first { $0.id == queued.id }?.stage, .queued)
            await service.activateScheduling()
            try await waitFor { FileManager.default.fileExists(atPath: root.appendingPathComponent(queued.id.uuidString).appendingPathComponent("worker-started").path) }
            try await service.detachCheckout(.request(queued.id))
        }
    }

    func testPublicationPreparationResumesAfterSleepAndCancelledWaiterLeavesNoWork() async throws {
        let (root, script) = try recoveryFixture()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        try """
        import contextlib,json,os,sys
        with contextlib.suppress(PermissionError): os.setsid()
        print(json.dumps({'event':'preparePublication','requiredPreviewShaderIDs':[]}),flush=True)
        reply=json.loads(sys.stdin.readline())
        assert reply['ok'],reply
        print(json.dumps({'event':'publicationReady'}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let gate = RequestPreparationGate()
        let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in
            await gate.hold(); return try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]])
        }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        try await service.initialize(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        let rebuild = Task { try await service.ensurePublication(force: true) }
        try await waitFor { await gate.entered }
        await service.suspend(); await service.resume(); await gate.release()
        try await rebuild.value
        let status = await service.publicationStatus()
        XCTAssertNotNil(status)
        await service.suspend()
        let cancelled = Task { try await service.ensurePublication(force: true) }
        try await waitFor { await service.pendingPublicationWaiterCount == 1 }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled waiter succeeded") } catch is CancellationError {}
        let pending = await service.pendingPublicationWaiterCount
        XCTAssertEqual(pending, 0)
        await service.resume()
        let unchanged = await service.publicationStatus()
        XCTAssertEqual(unchanged?.revision, status?.revision)
        XCTAssertEqual(unchanged?.sequence, status?.sequence)
    }

    func testSetupInterruptionWaitsForExitAndCannotEnableAfterQuickResume() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import contextlib,json,os,signal,sys,time
        from pathlib import Path
        with contextlib.suppress(PermissionError): os.setsid()
        job=Path(sys.argv[3])
        def stop(*args):
            (job/'stopping').touch()
            while (job/'hold-exit').exists(): time.sleep(.005)
            raise SystemExit(1)
        signal.signal(signal.SIGTERM,stop)
        (job/'setup-started').touch()
        while True: time.sleep(.005)
        """.write(to: script, atomically: true, encoding: .utf8)
        let setup = root.appendingPathComponent("setup")
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        try Data().write(to: setup.appendingPathComponent("hold-exit"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        try await service.initialize(configuration: .init(repository: root.path, enabled: false))
        let verify = Task { try await service.verify(configuration: .init(repository: root.path, enabled: false)) }
        try await waitFor { FileManager.default.fileExists(atPath: setup.appendingPathComponent("setup-started").path) }
        await service.suspend(); await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath: setup.appendingPathComponent("stopping").path) }
        try FileManager.default.removeItem(at: setup.appendingPathComponent("hold-exit"))
        do { try await verify.value; XCTFail("Interrupted setup enabled requests") } catch {}
        let configuration = await service.configurationValue()
        XCTAssertFalse(configuration.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.appendingPathComponent("process.json").path))
    }

    func testSlowRecoveryWriteDoesNotBlockStopOrDiscardRetainedWork() async throws {
        let (root, script) = try recoveryFixture(), gate = HeldRecoveryWriter()
        try """
        import json,signal,sys,time
        from pathlib import Path
        job=Path(sys.argv[3])
        def stop(*args):(job/'stopped').touch();raise SystemExit(130)
        signal.signal(signal.SIGTERM,stop)
        (job/'owned-patch').write_bytes(b'keep during slow persistence')
        print(json.dumps(dict(event='failure',failureKind='supervision',recoveryRequired=True,message='Unresolved supervision fault')),flush=True)
        while True:print('still draining',file=sys.stderr,flush=True);time.sleep(.01)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, recoveryWriter: { try gate.write($0, $1) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Keep work", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let job = root.appendingPathComponent(request.id.uuidString)
        gate.arm(); defer { gate.release() }
        await service.resume(); try await waitFor { gate.entered }
        let stop = Task { await service.suspend() }
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("stopped").path) }
        let config = await service.configurationValue(); XCTAssertEqual(config.repository, root.path)
        gate.release(); await stop.value
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("owned-patch")), Data("keep during slow persistence".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
    }

    func testCrashLeftInitialMaintenanceCanBeReplacedAfterSettlement() async throws {
        for pendingBinding in [false, true] {
            let (root, script) = try recoveryFixture(), setup = root.appendingPathComponent("setup")
            let original = ShaderRequestConfiguration(repository: root.path)
            var abandoned = try RequestWorkerOperation.begin(mode: "preflight", configuration: original, in: setup)
            if pendingBinding {
                try FileManager.default.removeItem(at: setup.appendingPathComponent("configuration.json"))
                abandoned.binding = .init(predecessor: nil, previous: nil, replacement: try RequestWorkerOperation.encodedConfiguration(original, id: abandoned.id))
                try abandoned.save(in: setup)
            }
            let service = try await recoveryService(root, script: script, enabled: false); await service.resume()
            let other = root.appendingPathComponent("other"); try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            var replacement = original; replacement.repository = other.path; replacement.model = "changed model"
            try await service.verify(configuration: replacement)
            XCTAssertNotEqual(try RequestWorkerOperation.read(in: setup)?.id, abandoned.id)
            XCTAssertEqual(try RequestWorkerOperation.read(in: setup)?.phase, .complete)
            let accepted = await service.configurationValue(); XCTAssertEqual(accepted.repository, RequestPaths.canonical(other)); XCTAssertEqual(accepted.model, replacement.model)
        }
    }

    func testInitialMaintenanceReplacementDoesNotBypassRetryOrCreativeBindings() throws {
        let (root, _) = try recoveryFixture(), old = ShaderRequestConfiguration(repository: root.path)
        var changed = old; changed.model = "new model"
        for mode in ["preflight", "publication", "run", "discard"] {
            for phase in [RequestWorkerOperation.Phase.initial, .retryPending, .retryRunning, .paused] {
                if phase == .initial && ["preflight", "publication"].contains(mode) { continue }
                let job = root.appendingPathComponent(mode + phase.rawValue)
                var value = try RequestWorkerOperation.begin(mode: mode, configuration: old, in: job)
                value.phase = phase; try value.save(in: job)
                XCTAssertThrowsError(try RequestWorkerOperation.begin(mode: mode, configuration: changed, in: job, replacingInitialMaintenance: true))
                XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.id, value.id)
            }
        }
    }

    func testRetryRecoveryFinishesPendingDetachWithUnverifiableMarkers() async throws {
        let (root, script) = try recoveryFixture(), job = root.appendingPathComponent("publication"), config = ShaderRequestConfiguration(repository: root.path)
        _ = try RequestWorkerOperation.begin(mode: "publication", configuration: config, in: job)
        try FileManager.default.createSymbolicLink(at: job.appendingPathComponent("supervision.json"), withDestinationURL: job.appendingPathComponent("missing"))
        let key = RequestPaths.canonical(job)
        var store = RequestRecoveryStore(); store.entries[key] = .init(journal: key, requestID: nil, configuration: config, disposition: .detach, message: "Pending detach", archiveID: UUID())
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = try await recoveryService(root, script: script, enabled: false)
        try await service.retryReconciliation()
        let remaining = await service.recoveryStatuses(); XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("supervision.json")))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: job.path).contains { $0.hasPrefix("detached-") })
    }

    func testCompletingCancelledPublicationNeverRemovesPendingDetachIntent() async throws {
        let gate = RequestPreparationGate(), probe = PendingDetachWriteProbe()
        let f = try await publicationRecoveryFixture(gate: gate, recoveryWriter: { bytes, file in
            probe.observe(bytes, file: file); try RequestJournalWriter.write(bytes, to: file)
        })
        let publication = Task { try await f.service.ensurePublication(force: true) }
        await f.service.resume(); try await waitFor { await gate.entered }
        let detach = Task { try await f.service.detachCheckout(.selectedCheckout) }
        try await waitFor { await f.service.recoveryStatuses().contains { $0.disposition == .detach } }
        await gate.release(); try await detach.value
        do { try await publication.value; XCTFail("Detached publication succeeded") } catch is CancellationError {}
        XCTAssertFalse(probe.lostIntent)
    }

    func testCleanupPatchChangesOnlyMatchingToolFields() {
        let previous = ShaderRequestConfiguration(repository: "/tmp/owned", codex: "/old/codex", python: "/old/python", git: "/old/git", model: "old")
        var corrected = previous; corrected.python = "/fixed/python"; corrected.git = "/fixed/git"
        let repair = RequestRecoveryStore.ConfigurationRepair(previous: previous, corrected: corrected, requestIDs: [], updatePreferences: true)
        var newer = previous; newer.model = "new"; newer.codex = "/new/codex"; newer.shaderTool = "/new/tool"; newer.git = "/new/git"; newer.enabled = true
        var expected = newer; expected.python = corrected.python
        XCTAssertEqual(repair.applying(to: newer), expected)
    }

    func testPendingRepairProtectsSiblingsAndLegacyDeletedParticipantCanRetire() async throws {
        let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root), seed = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Cleanup", context: try context()), second = ShaderRequest(prompt: "Sibling", context: try context())
        for request in [first, second] {
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await seed.cancelQueued(request.id)
        }
        let file = root.appendingPathComponent("journal.json"), job = root.appendingPathComponent(first.id.uuidString)
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        let index = try XCTUnwrap(rows.firstIndex { (($0["status"] as? [String: Any])?["id"] as? String)?.lowercased() == first.id.uuidString.lowercased() })
        rows[index]["cleanupPending"] = true
        try JSONSerialization.data(withJSONObject: rows).write(to: file)
        let old = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: JSONSerialization.data(withJSONObject: rows[index]["configuration"]!))
        try JSONSerialization.data(withJSONObject: ["id": first.id.uuidString, "directory": RequestPaths.canonical(job)]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
        let writer = PublishedRepairFailure()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, recoveryWriter: { try writer.write($0, $1) })
        await service.suspend(); try await service.initialize(configuration: old); writer.arm()
        do { try await service.retryCleanup(first.id, repository: root.path, python: "/fixed/python", git: old.git); XCTFail("Uncertain persistence succeeded") } catch {}
        do { try await service.deleteFinished(second.id); XCTFail("Deleted a pending participant") } catch {}
        // Reproduce a terminal participant deleted by a previous app version.
        try FileManager.default.removeItem(at: root.appendingPathComponent(second.id.uuidString))
        rows.removeAll { (($0["status"] as? [String: Any])?["id"] as? String)?.lowercased() == second.id.uuidString.lowercased() }
        try JSONSerialization.data(withJSONObject: rows).write(to: file)
        let restarted = try await recoveryService(root, script: script)
        try await restarted.retryReconciliation()
        let remaining = await restarted.recoveryStatuses(); XCTAssertFalse(remaining.contains { $0.kind == .reconciliation })
    }

    func testCleanupPatchPreservesNewSettingsAndRebindsSibling() async throws {
        let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root)
        let initial = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Cleanup", context: try context()), second = ShaderRequest(prompt: "Sibling", context: try context())
        for request in [first, second] {
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await initial.cancelQueued(request.id)
        }
        let file = root.appendingPathComponent("journal.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        let firstIndex = try XCTUnwrap(rows.firstIndex { (($0["status"] as? [String: Any])?["id"] as? String)?.lowercased() == first.id.uuidString.lowercased() })
        let old = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: JSONSerialization.data(withJSONObject: rows[firstIndex]["configuration"]!))
        rows[firstIndex]["cleanupPending"] = true
        try JSONSerialization.data(withJSONObject: rows).write(to: file)
        let job = root.appendingPathComponent(first.id.uuidString), sibling = root.appendingPathComponent(second.id.uuidString)
        try JSONSerialization.data(withJSONObject: ["id": first.id.uuidString, "directory": RequestPaths.canonical(job)]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
        _ = try RequestWorkerOperation.begin(mode: "discard", configuration: old, in: job)
        _ = try RequestWorkerOperation.begin(mode: "run", configuration: old, in: sibling)
        var latest = old; latest.model = "new model"; latest.codex = "/new/codex"; latest.shaderTool = "/new/tool"
        try JSONEncoder().encode(latest).write(to: root.appendingPathComponent("preferences.json"))
        let service = try await recoveryService(root, script: script)
        let python = root.appendingPathComponent("python3")
        try FileManager.default.createSymbolicLink(atPath: python.path, withDestinationPath: old.python)
        try await service.retryCleanup(first.id, repository: root.path, python: python.path, git: old.git)
        let actual = await service.configurationValue()
        XCTAssertEqual(actual.model, latest.model); XCTAssertEqual(actual.codex, latest.codex); XCTAssertEqual(actual.shaderTool, latest.shaderTool)
        XCTAssertEqual(actual.python, python.path)
        var corrected = old; corrected.python = python.path
        let operation = try RequestWorkerOperation.begin(mode: "run", configuration: corrected, in: sibling)
        try RequestWorkerOperation.validateLaunch(id: operation.id, configuration: corrected, in: sibling)
    }

    func testGuidedMaintenanceRepairArchivesCorruptConfigurationAndRetainsTarget() async throws {
        for dangling in [false, true] {
            let (root, script) = try recoveryFixture(); _ = try initializeRecoveryGit(root)
            let original = ShaderRequestConfiguration(repository: root.path)
            let job = root.appendingPathComponent("setup"), file = job.appendingPathComponent("configuration.json")
            let old = try RequestWorkerOperation.begin(mode: "preflight", configuration: original, in: job)
            try FileManager.default.removeItem(at: file)
            if dangling { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("missing")) }
            else { try Data("{".utf8).write(to: file) }
            let key = RequestPaths.canonical(job), entry = RequestRecoveryStore.Entry(journal: key, requestID: nil, configuration: nil, disposition: .resume, message: "Configuration is unreadable")
            var store = RequestRecoveryStore(); store.entries[key] = entry
            try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
            let service = try await recoveryService(root, script: script, enabled: false)
            let statuses = await service.recoveryStatuses(); XCTAssertNotNil(statuses.first?.repairConfiguration)
            var wrong = original; wrong.repository = root.appendingPathComponent("other").path
            do { try await service.repairMaintenanceRecovery(entry.id, configuration: wrong); XCTFail("Wrong checkout was accepted") } catch is RequestWorkerOwnershipError {}
            try await service.repairMaintenanceRecovery(entry.id, configuration: original)
            let repaired = try XCTUnwrap(RequestWorkerOperation.read(in: job)); XCTAssertNotEqual(repaired.id, old.id)
            let archived = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: job, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("detached-") })
            if dangling { XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: archived.appendingPathComponent("configuration.json").path), root.appendingPathComponent("missing").path) }
            else { XCTAssertEqual(try Data(contentsOf: archived.appendingPathComponent("configuration.json")), Data("{".utf8)) }
            await service.resume(); try await service.verify(configuration: original)
            let recoveries = await service.recoveryStatuses(); XCTAssertTrue(recoveries.isEmpty)
        }
    }

    func testRepairBindingReplaysEveryDurableBoundary() throws {
        let (root, _) = try recoveryFixture(), old = ShaderRequestConfiguration(repository: root.path)
        var corrected = old; corrected.python = "/new/python"
        for phase in 1...3 {
            let job = root.appendingPathComponent("binding-\(phase)")
            let previous = try RequestWorkerOperation.begin(mode: "run", configuration: old, in: job), replacement = UUID()
            // The ordinary binding coordinator covers the same pending/configuration/commit boundaries;
            // the repair API must subsequently accept exactly that replacement and reject other IDs.
            var next = RequestWorkerOperation(id: replacement, mode: "run", target: .init(corrected))
            next.binding = .init(predecessor: previous.id, previous: try RequestWorkerOperation.encodedConfiguration(old, id: previous.id), replacement: try RequestWorkerOperation.encodedConfiguration(corrected, id: replacement))
            try next.save(in: job)
            if phase >= 2 { try RequestWorkerOperation.encodedConfiguration(corrected, id: replacement).write(to: job.appendingPathComponent("configuration.json")) }
            if phase == 3 { next.binding = nil; try next.save(in: job) }
            try RequestWorkerOperation.repair(in: job, mode: "run", previous: old, corrected: corrected, oldID: previous.id, newID: replacement)
            try RequestWorkerOperation.validateLaunch(id: replacement, configuration: corrected, in: job)
            XCTAssertThrowsError(try RequestWorkerOperation.repair(in: job, mode: "run", previous: old, corrected: corrected, oldID: previous.id, newID: UUID()))
        }
    }

    func testMaintenanceStatusUsesPreparedCacheAndRevalidatesStaleBinding() async throws {
        let (root, script) = try recoveryFixture(); _ = try initializeRecoveryGit(root)
        let config = ShaderRequestConfiguration(repository: root.path), journal = root.appendingPathComponent("setup"), reader = HeldProposalReader()
        let operation = try RequestWorkerOperation.begin(mode: "preflight", configuration: config, in: journal)
        var entry = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(journal), configuration: nil, disposition: .resume, message: "Repair configuration")
        entry.primaryDiagnostic = entry.message
        var store = RequestRecoveryStore(); store.entries[entry.journal] = entry
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, readMaintenanceProposal: { try reader.read($0) })
        await service.suspend()
        let startup = Task { try await service.initialize(configuration: config) }
        defer { reader.release(); startup.cancel() }
        try await waitFor { reader.entered }
        let whileReading = await service.recoveryStatuses(); XCTAssertEqual(whileReading.count, 1)
        let jobs = await service.allJobs(); XCTAssertTrue(jobs.isEmpty)
        reader.release(); try await startup.value
        for _ in 0..<100 { let statuses = await service.recoveryStatuses(); XCTAssertNotNil(statuses.first?.repairConfiguration) }
        XCTAssertEqual(reader.count, 1)
        var changed = operation; changed.target = .init(ShaderRequestConfiguration(repository: root.appendingPathComponent("wrong").path)); try changed.save(in: journal)
        do { try await service.repairMaintenanceRecovery(entry.id, configuration: config); XCTFail("Stale proposal changed another checkout") } catch {}
        try await waitFor { reader.count >= 2 }
        let fresh = await service.recoveryStatuses(); XCTAssertNotEqual(fresh.first?.repairConfiguration?.repository, config.repository)
        XCTAssertEqual(try RequestWorkerOperation.read(in: journal)?.id, operation.id)
    }

    func testExplicitLegacyCleanupBindingRepairRequiresRecordedCheckoutAndOptIn() throws {
        let (root, _) = try recoveryFixture(), previous = ShaderRequestConfiguration(repository: root.path)
        var corrected = previous; corrected.python = "/corrected/python"
        for expected in [UUID?.none, UUID?.some(UUID())] {
            let job = root.appendingPathComponent(UUID().uuidString)
            var legacy = try RequestWorkerOperation.begin(mode: "discard", configuration: previous, in: job)
            legacy.formatVersion = 1; legacy.target = nil; try legacy.save(in: job)
            try RequestWorkerOperation.encodedConfiguration(previous, id: expected).write(to: job.appendingPathComponent("configuration.json"))
            let replacement = UUID()
            XCTAssertThrowsError(try RequestWorkerOperation.repair(in: job, mode: "discard", previous: previous, corrected: corrected, oldID: legacy.id, newID: replacement))
            try RequestWorkerOperation.repair(in: job, mode: "discard", previous: previous, corrected: corrected, oldID: legacy.id, newID: replacement, repairLegacyMismatch: true)
            try RequestWorkerOperation.validateLaunch(id: replacement, configuration: corrected, in: job)
        }
        let job = root.appendingPathComponent("modern")
        let modern = try RequestWorkerOperation.begin(mode: "discard", configuration: previous, in: job)
        try RequestWorkerOperation.encodedConfiguration(previous, id: UUID()).write(to: job.appendingPathComponent("configuration.json"))
        XCTAssertThrowsError(try RequestWorkerOperation.repair(in: job, mode: "discard", previous: previous, corrected: corrected, oldID: modern.id, newID: UUID(), repairLegacyMismatch: true))
    }

    func testMaintenanceRepairResumesItsExactIntentAndRejectsDetachAndConflicts() async throws {
        for detach in [false, true] {
            let (root, script) = try recoveryFixture(); _ = try initializeRecoveryGit(root)
            let config = ShaderRequestConfiguration(repository: root.path), journal = root.appendingPathComponent("setup")
            let operation = try RequestWorkerOperation.begin(mode: "preflight", configuration: config, in: journal)
            try Data("corrupt".utf8).write(to: journal.appendingPathComponent("configuration.json"))
            let repair = RequestRecoveryStore.MaintenanceRepair(operation: operation, configuration: config)
            var entry = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(journal), configuration: config, disposition: detach ? .detach : .resume, message: "Repair fixture")
            entry.maintenanceRepair = repair; entry.archiveID = detach ? UUID() : nil
            var store = RequestRecoveryStore(); store.entries[entry.journal] = entry
            try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
            let service = try await recoveryService(root, script: script, enabled: false)
            var changed = config; changed.model = "conflicting proposal"
            do { try await service.repairMaintenanceRecovery(entry.id, configuration: changed); XCTFail("Conflicting repair accepted") } catch {}
            let stillPending = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
            XCTAssertEqual(stillPending.entries[entry.journal]?.maintenanceRepair?.replacementID, repair.replacementID)
            XCTAssertEqual(stillPending.entries[entry.journal]?.maintenanceRepair?.archiveID, repair.archiveID)
            if detach {
                do { try await service.repairMaintenanceRecovery(entry.id, configuration: config); XCTFail("Pending Detach was replaced") } catch {}
                XCTAssertEqual(try Data(contentsOf: journal.appendingPathComponent("configuration.json")), Data("corrupt".utf8))
            } else {
                try await service.repairMaintenanceRecovery(entry.id, configuration: config)
                XCTAssertEqual(try RequestWorkerOperation.read(in: journal)?.id, repair.replacementID)
                XCTAssertEqual(try Data(contentsOf: journal.appendingPathComponent("detached-" + repair.archiveID.uuidString).appendingPathComponent("configuration.json")), Data("corrupt".utf8))
            }
        }
    }

    func testRepairReplayAcceptsOnlyTrustedPreferenceToolRelocation() async throws {
        for trusted in [true, false] {
            let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root), seed = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Repair retained configuration", context: try context())
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await seed.cancelQueued(request.id)
            let file = root.appendingPathComponent("journal.json"), job = root.appendingPathComponent(request.id.uuidString)
            var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
            let old = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: JSONSerialization.data(withJSONObject: rows[0]["configuration"]!))
            rows[0]["cleanupPending"] = true; try JSONSerialization.data(withJSONObject: rows).write(to: file)
            try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": RequestPaths.canonical(job)]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
            let operation = try RequestWorkerOperation.begin(mode: "discard", configuration: old, in: job)
            let python = root.appendingPathComponent("python3"); try FileManager.default.createSymbolicLink(atPath: python.path, withDestinationPath: old.python)
            var corrected = old; corrected.python = python.path
            var repair = RequestRecoveryStore.ConfigurationRepair(previous: old, corrected: corrected, requestIDs: [request.id], updatePreferences: true)
            repair.version = 2; repair.preferences = .init(previous: old, corrected: corrected)
            repair.participants = [.init(requestID: request.id, change: .init(previous: old, corrected: corrected), mode: "discard", oldID: operation.id)]
            var entry = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(job), requestID: request.id, configuration: old, disposition: .cleanup, message: "Replay repair")
            entry.configurationRepair = repair
            var store = RequestRecoveryStore(); store.entries[entry.journal] = entry
            try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json")); try JSONEncoder().encode(old).write(to: root.appendingPathComponent("preferences.json"))
            var startup = old; startup.shaderTool = "/current/app/Tools/holodeck-shader-tool"
            // An unrelated saved tool remains authoritative and must conflict
            // with the repair's recorded old/new preferences.
            if !trusted { try JSONEncoder().encode(startup).write(to: root.appendingPathComponent("preferences.json")) }
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, bundledShaderTool: trusted ? startup.shaderTool : "/another/tool")
            await service.suspend(); try await service.initialize(configuration: startup)
            if trusted {
                try await service.retryReconciliation()
                let accepted = await service.configurationValue(); XCTAssertEqual(accepted.shaderTool, startup.shaderTool); XCTAssertEqual(accepted.python, corrected.python)
                let captured = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: job.appendingPathComponent("configuration.json")))
                XCTAssertEqual(captured.shaderTool, old.shaderTool)
            } else {
                do { try await service.retryReconciliation(); XCTFail("Untrusted tool relocation accepted") } catch {}
                let accepted = await service.configurationValue(); XCTAssertEqual(accepted.python, old.python)
            }
        }
    }

    func testFinalCommitWakeupStartsQueuedWorkAfterOverlappingDeletion() async throws {
        let (root, script) = try recoveryFixture(), gate = HeldRecoveryWriter(empty: true)
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3])
        if (job/'first').exists():
            if not (job/'once').exists():
                (job/'once').touch()
                print(json.dumps(dict(event='failure',message='fixture supervision fault',failureKind='supervision',retryable=True)),flush=True)
                raise SystemExit(1)
            (job/'retry-started').touch()
            while not (job/'finish').exists():time.sleep(.002)
        else:(job/'started').touch()
        print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, recoveryWriter: { try gate.write($0, $1) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let a = ShaderRequest(prompt: "first", context: try context()), b = ShaderRequest(prompt: "next", context: try context()), c = ShaderRequest(prompt: "delete", context: try context())
        for (index, request) in [a,b,c].enumerated() { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-\(index)") }
        let job = root.appendingPathComponent(a.id.uuidString)
        try Data().write(to: job.appendingPathComponent("first")); try await service.cancelQueued(c.id)
        await service.resume(); try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("retry-started").path) }
        gate.arm(); defer { gate.release() }
        try Data().write(to: job.appendingPathComponent("finish")); try await waitFor { gate.entered }
        let deletion = Task { try await service.deleteFinished(c.id) }
        try await waitFor { await service.hasPendingStorageChange }
        gate.release(); try await deletion.value
        try await waitFor { FileManager.default.fileExists(atPath: root.appendingPathComponent(b.id.uuidString).appendingPathComponent("started").path) }
        await service.suspend()
    }

    func testStorageFaultRestoresRejectedSubmissionAndExposesRecoveryAndRebuildFailure() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let journal = root.appendingPathComponent("journal.json"), backup = root.appendingPathComponent("accepted-journal.json")
        try FileManager.default.moveItem(at: journal, to: backup)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let request = ShaderRequest(prompt: "Reject rather than silently enqueue", context: try context())
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV"); XCTFail("Rejected write succeeded") }
        catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        let jobs = await service.allJobs(); XCTAssertFalse(jobs.contains { $0.id == request.id })
        let recovery = await service.recoveryStatuses(); XCTAssertEqual(recovery.filter { $0.kind == .persistence }.count, 1)
        var latestFault: RequestPersistence.Fault?
        do { try await service.retryReconciliation(); XCTFail("Obstructed restoration succeeded") }
        catch { latestFault = error as? RequestPersistence.Fault; XCTAssertNotNil(latestFault) }
        let failedRecovery = await service.recoveryStatuses()
        let currentFaultID = try XCTUnwrap(failedRecovery.first { $0.kind == .persistence }?.id)
        XCTAssertEqual(currentFaultID, recovery.first { $0.kind == .persistence }?.id, "Storage recovery keeps a stable row identity")
        do { try await service.disable(); XCTFail("A failed recovery opened the storage gate") }
        catch {
            XCTAssertEqual((error as? RequestPersistence.Fault)?.id, latestFault?.id)
            XCTAssertEqual((error as? RequestPersistence.Fault)?.generation, latestFault?.generation)
        }
        let finished = expectation(description: "Rebuild fails promptly")
        let rebuilding = Task {
            do { try await service.ensurePublication(force: true); XCTFail("Blocked Rebuild succeeded") }
            catch { XCTAssertTrue(error.localizedDescription.contains("Storage recovery")) }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2); rebuilding.cancel()
        try FileManager.default.removeItem(at: journal); try FileManager.default.moveItem(at: backup, to: journal)
        try await service.retryReconciliation()
        let restored = await service.allJobs(); XCTAssertFalse(restored.contains { $0.id == request.id })
        let after = await service.recoveryStatuses(); XCTAssertFalse(after.contains { $0.kind == .persistence })
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let accepted = await service.allJobs(); XCTAssertTrue(accepted.contains { $0.id == request.id })
    }

    func testAcceptedDeletionSurvivesFinalMetadataFailureAndRestart() async throws {
        let (root, script) = try recoveryFixture()
        let journal = root.appendingPathComponent("journal.json"), backup = root.appendingPathComponent("accepted-deletion.json")
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, removeRecordDirectory: { job in
            try FileManager.default.removeItem(at: job)
            try FileManager.default.moveItem(at: journal, to: backup)
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Accepted deletion", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await service.cancelQueued(request.id)
        try await service.deleteFinished(request.id) // Durable intent has accepted deletion; physical finalization cannot reject it.
        let jobs = await service.allJobs(); XCTAssertTrue(jobs.isEmpty)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString)))
        let statuses = await service.recoveryStatuses()
        XCTAssertTrue(statuses.contains { $0.kind == .persistence && $0.message.contains("finish accepted record deletion") && $0.message.contains("journal.json") })
        let tombstone = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [[String: Any]])?.first)
        XCTAssertEqual(tombstone["deletionPending"] as? Bool, true)
        try FileManager.default.removeItem(at: journal); try FileManager.default.moveItem(at: backup, to: journal)
        let restarted = try await recoveryService(root, script: script)
        try await restarted.retryReconciliation()
        let remaining = await restarted.allJobs(), recoveries = await restarted.recoveryStatuses()
        XCTAssertTrue(remaining.isEmpty); XCTAssertTrue(recoveries.isEmpty)
    }

    func testRejectedClarificationAnswerDoesNotReappearAfterStorageRecovery() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        try """
        import json, sys
        from pathlib import Path
        second = (Path(sys.argv[3])/'answer.json').exists()
        question, options = ('Keep colors?', ['Yes', 'No']) if second else ('Choose output', ['Edit', 'Create'])
        print(json.dumps(dict(event='clarification',question=question,options=options)),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        defer { Task { await service.suspend() } }
        let request = ShaderRequest(prompt: "Clarify", context: try context())
        let job = root.appendingPathComponent(request.id.uuidString), answer = job.appendingPathComponent("answer.json")
        let journal = root.appendingPathComponent("journal.json"), backup = root.appendingPathComponent("accepted-journal.json")
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.allJobs().first?.clarification?.question == "Choose output" }
        let firstStatus = await service.allJobs().first
        let firstSequence = try XCTUnwrap(firstStatus?.sequence)
        _ = try await service.control(operation: "requestAnswer", payload: .init(requestID: request.id, answer: "Create",
            clarificationSequence: firstSequence), deviceID: "TV")
        let firstAnswer = try Data(contentsOf: answer)
        try await waitFor { await service.allJobs().first?.clarification?.question == "Keep colors?" }
        let secondStatus = await service.allJobs().first
        let secondSequence = try XCTUnwrap(secondStatus?.sequence)
        XCTAssertNotEqual(firstSequence, secondSequence)
        try await waitFor {
            (try? RequestWorkerOperation.read(in: job)?.phase) == .complete &&
            !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json"))
        }
        await service.suspend()
        // Marker removal precedes the final retirement snapshot. Wait for its
        // durable dispatch removal before replacing a file from outside the writer.
        try await waitFor {
            guard let bytes = try? Data(contentsOf: root.appendingPathComponent("journal.json")),
                  let rows = try? JSONSerialization.jsonObject(with: bytes) as? [[String: Any]] else { return false }
            return rows.first?["dispatch"] == nil
        }
        try FileManager.default.moveItem(at: journal, to: backup); try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        do {
            _ = try await service.control(operation: "requestAnswer", payload: .init(requestID: request.id,
                answer: "Rejected answer", clarificationSequence: secondSequence), deviceID: "TV")
            XCTFail("Rejected answer succeeded")
        } catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        do {
            _ = try await service.control(operation: "requestAnswer", payload: .init(requestID: request.id, answer: "  "), deviceID: "TV")
            XCTFail("Blank answer entered storage recovery")
        } catch ShaderRequestError.invalidRequest {}
        let rejected = await service.allJobs().first
        XCTAssertEqual(rejected?.stage, .awaitingClarification); XCTAssertEqual(rejected?.clarification?.question, "Keep colors?")
        XCTAssertEqual(try Data(contentsOf: answer), firstAnswer)
        try FileManager.default.removeItem(at: journal); try FileManager.default.moveItem(at: backup, to: journal)
        try await service.retryReconciliation()
        let recovered = await service.allJobs().first; XCTAssertEqual(recovered?.stage, .awaitingClarification)
        XCTAssertEqual(try Data(contentsOf: answer), firstAnswer)
        let restarted = try await recoveryService(root, script: script)
        addTeardownBlock { await restarted.suspend() }
        do {
            _ = try await restarted.control(operation: "requestAnswer", payload: .init(requestID: request.id,
                answer: "Create", clarificationSequence: firstSequence), deviceID: "TV")
            XCTFail("An answer without the current round was accepted")
        } catch ShaderRequestError.unavailable(let message) {
            XCTAssertTrue(message.contains("latest question"))
        }
        let pending = await restarted.allJobs().first
        XCTAssertEqual(pending?.stage, .awaitingClarification)
        XCTAssertEqual(pending?.sequence, secondSequence)
        XCTAssertEqual(try Data(contentsOf: answer), firstAnswer)
        _ = try await restarted.control(operation: "requestAnswer", payload: .init(requestID: request.id, answer: "Yes",
            clarificationSequence: secondSequence), deviceID: "TV")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: answer)) as? [String: Any])
        let rounds = try XCTUnwrap(saved["clarifications"] as? [[String: Any]])
        XCTAssertEqual(rounds.map { $0["answer"] as? String }, ["Create", "Yes"])
        XCTAssertEqual(rounds.map { $0["question"] as? String }, ["Choose output", "Keep colors?"])
        XCTAssertEqual(rounds.map { $0["options"] as? [String] }, [["Edit", "Create"], ["Yes", "No"]])
        try FileManager.default.moveItem(at: journal, to: backup)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let other = ShaderRequest(prompt: "Test write admission", context: try context())
        do {
            _ = try await restarted.control(operation: "requestSubmit", payload: .init(request: other), deviceID: "TV-B")
            XCTFail("Write bypassed blocked storage")
        } catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        do {
            _ = try await restarted.control(operation: "requestAnswer", payload: .init(requestID: request.id, answer: "Yes",
                clarificationSequence: secondSequence), deviceID: "TV")
            XCTFail("Duplicate answer entered storage recovery")
        } catch ShaderRequestError.invalidRequest {}
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.moveItem(at: backup, to: journal)
    }

    func testLegacyClarificationAnswerEndsOnlyItsRequestAndPreservesParkedWork() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        try "import json; print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)"
            .write(to: script, atomically: true, encoding: .utf8)
        addTeardownBlock { await service.suspend() }
        let request = ShaderRequest(prompt: "Clarify", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        let job = root.appendingPathComponent(request.id.uuidString)
        try await waitFor {
            let status = await service.allJobs().first
            return status?.stage == .awaitingClarification && (try? RequestWorkerOperation.read(in: job)?.phase) == .complete &&
                !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json"))
        }
        let candidate = job.appendingPathComponent("candidate-checkpoint.json"), history = job.appendingPathComponent("answer.json")
        let patchBytes = Data(#"{"patch":"b2xk","untracked":{}}"#.utf8)
        let historyBytes = Data(#"{"clarifications":[{"question":"Earlier question","options":["Yes"],"answer":"Yes"}]}"#.utf8)
        try patchBytes.write(to: candidate)
        try historyBytes.write(to: history)
        let payload = try JSONDecoder().decode(ShaderRequestControl.self,
            from: Data(#"{"requestID":"\#(request.id.uuidString)","answer":"A"}"#.utf8))
        do {
            _ = try await service.control(operation: "requestAnswer", payload: payload, deviceID: "another-TV")
            XCTFail("Another TV ended the pending request")
        } catch ShaderRequestError.notFound {}
        @Sendable func upgradeMessage(from host: ShaderRequestService) async throws -> String {
            do {
                _ = try await host.control(operation: "requestAnswer", payload: payload, deviceID: "TV")
                XCTFail("The legacy client did not receive an upgrade message")
                return ""
            } catch ShaderRequestError.unavailable(let diagnostic) {
                return diagnostic
            }
        }
        let awaiting = await service.allJobs().first
        let sequence = try XCTUnwrap(awaiting?.sequence)
        async let first = upgradeMessage(from: service)
        async let second = upgradeMessage(from: service)
        let (message, concurrentRetry) = try await (first, second)
        XCTAssertTrue(message.contains("Update Holodeck"))
        XCTAssertEqual(concurrentRetry, message)
        let restarted = try await recoveryService(root, script: script)
        addTeardownBlock { await restarted.suspend() }
        for host in [service, restarted] {
            let general = try await host.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
            XCTAssertTrue(general.jobs.isEmpty)
            let status = try await host.control(operation: "requestStatus", payload: .init(requestID: request.id), deviceID: "TV")
            XCTAssertEqual(status.jobs.first?.stage, .failed)
            XCTAssertFalse(status.jobs.first?.blocksBrowsing ?? true)
            XCTAssertNil(status.jobs.first?.clarification)
            XCTAssertEqual(status.jobs.first?.message, message)
            XCTAssertEqual(status.jobs.first?.sequence, sequence + 1)
            let replayed = try await upgradeMessage(from: host)
            XCTAssertEqual(replayed, message)
            do {
                _ = try await host.control(operation: "requestAnswer", payload: payload, deviceID: "another-TV")
                XCTFail("Another TV replayed the upgrade response")
            } catch ShaderRequestError.notFound {}
        }
        XCTAssertEqual(try Data(contentsOf: candidate), patchBytes)
        XCTAssertEqual(try Data(contentsOf: history), historyBytes)
        let next = ShaderRequest(prompt: "Try again", context: try context())
        let accepted = try await restarted.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "TV")
        XCTAssertEqual(accepted.jobs.first?.id, next.id)
    }

    func testLegacyClarificationOverBudgetFinishesWithoutRewritingHistory() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        try "import json; print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)"
            .write(to: script, atomically: true, encoding: .utf8)
        addTeardownBlock { await service.suspend() }
        let request = ShaderRequest(prompt: "Clarify", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.allJobs().first?.stage == .awaitingClarification }
        let job = root.appendingPathComponent(request.id.uuidString)
        try await waitFor {
            (try? RequestWorkerOperation.read(in: job)?.phase) == .complete &&
                !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json"))
        }
        await service.suspend()
        let url = job.appendingPathComponent("answer.json")
        let oldHistory = try JSONEncoder().encode(String(repeating: "x", count: 48 * 1024))
        try oldHistory.write(to: url)
        let pending = await service.allJobs().first
        let reply = try await service.control(operation: "requestAnswer", payload: .init(requestID: request.id, answer: "A",
            clarificationSequence: try XCTUnwrap(pending?.sequence)), deviceID: "TV")
        XCTAssertEqual(reply.jobs.first?.stage, .failed)
        XCTAssertTrue(reply.jobs.first?.message.contains("narrower") == true)
        XCTAssertEqual(try Data(contentsOf: url), oldHistory)
    }

    func testDirectPayloadWriteFaultClosesTheSameServiceGate() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Payload write failure", context: try context())
        let bad = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("request.json")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV"); XCTFail("Directory payload succeeded") }
        catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        let poll = try await service.control(operation: "requestPoll", payload: .init(), deviceID: "TV")
        XCTAssertFalse(poll.enabled); XCTAssertTrue(poll.message.contains("requestSubmit"))
        let recovery = await service.recoveryStatuses(); XCTAssertTrue(recovery.contains { $0.kind == .persistence })
        try FileManager.default.removeItem(at: bad)
        try await service.retryReconciliation()
        let jobs = await service.allJobs(); XCTAssertTrue(jobs.isEmpty)
    }

    func testRejectedSettingsAndDeletionRetainAcceptedStateAndExactFiles() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Keep rejected deletion", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await service.cancelQueued(request.id)
        let job = root.appendingPathComponent(request.id.uuidString), retained = Data([0,255,13,10])
        try retained.write(to: job.appendingPathComponent("retained"))
        let journal = root.appendingPathComponent("journal.json"), backup = root.appendingPathComponent("accepted-journal.json")
        try FileManager.default.moveItem(at: journal, to: backup); try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        do { try await service.deleteFinished(request.id); XCTFail("Rejected deletion succeeded") } catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("retained")), retained)
        let jobs = await service.allJobs(); XCTAssertTrue(jobs.contains { $0.id == request.id })
        try FileManager.default.removeItem(at: journal); try FileManager.default.moveItem(at: backup, to: journal)
        try await service.retryReconciliation()
        let preferences = root.appendingPathComponent("preferences.json")
        try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
        do { try await service.disable(); XCTFail("Rejected settings succeeded") } catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        let configuration = await service.configurationValue(); XCTAssertTrue(configuration.enabled)
    }

    func testOrdinaryFailureCannotMaskUnverifiableSettlementEvidence() async throws {
        let (root, script) = try recoveryFixture(), job = root.appendingPathComponent("job")
        try """
        import json,sys
        from pathlib import Path
        job=Path(sys.argv[3])
        (job/'children.json').write_text('{')
        (job/'owned-patch').write_bytes(bytes([0,255,13,10]))
        print(json.dumps(dict(event='failure',message='Original ordinary failure')),flush=True)
        raise SystemExit(1)
        """.write(to: script, atomically: true, encoding: .utf8)
        let worker = RequestWorkerProcess(script: script)
        do { for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: job) {}; XCTFail("Evidence failure succeeded") }
        catch { XCTAssertTrue(error is RequestWorkerEvidenceError); XCTAssertTrue(error.localizedDescription.contains("Original ordinary failure")) }
        do { try await worker.waitForExit(); XCTFail("Unverified evidence reported clean settlement") }
        catch { XCTAssertTrue(error is RequestWorkerEvidenceError) }
        XCTAssertTrue(worker.recordedFailure is ShaderRequestError)
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("owned-patch")), Data([0,255,13,10]))
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("children.json")))
    }

    func testNativeStorageFaultPrecedesBufferedOrdinaryFailure() async throws {
        let (root, script) = try recoveryFixture(), worker = RequestWorkerProcess(script: script)
        try "print('{\"event\":\"failure\",\"message\":\"ordinary failure\"}',flush=True)\nraise SystemExit(1)".write(to: script, atomically: true, encoding: .utf8)
        worker.beforeLogWrite = { throw POSIXError(.ENOSPC) }
        do { for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {} }
        catch { XCTAssertTrue(error is RequestWorkerSupervisionError) }
        try await worker.waitForExit()
        XCTAssertTrue(worker.recordedFailure is RequestWorkerSupervisionError)
        XCTAssertThrowsError(try worker.reply(true)) { XCTAssertTrue($0 is RequestWorkerSupervisionError) }
    }

    func testRecordedFailureSurvivesReplyAfterWorkerRetirement() async throws {
        let (root, script) = try recoveryFixture(), worker = RequestWorkerProcess(script: script)
        try """
        print('{"event":"failure","failureKind":"supervision","message":"Original supervision fault"}',flush=True)
        raise SystemExit(7)
        """.write(to: script, atomically: true, encoding: .utf8)
        var events = worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")).makeAsyncIterator()
        _ = try await events.next(); try await worker.waitForExit()
        XCTAssertThrowsError(try worker.reply(true)) {
            XCTAssertTrue($0 is RequestWorkerSupervisionError)
            XCTAssertEqual($0.localizedDescription, "Original supervision fault")
        }
        do { _ = try await events.next(); XCTFail("Failed worker succeeded") }
        catch { XCTAssertTrue(error is RequestWorkerSupervisionError) }
    }

    func testRecordedFaultDuringPublicationPreparationRetainsPatchAndRetries() async throws {
        let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate)
        let original = try String(contentsOf: f.script, encoding: .utf8)
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3])
        if sys.argv[1]=='run':
            counter=job/'attempts';n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
            (job/'owned-patch').write_bytes(b'keep exact unpublished bytes\\r\\n')
            if n==1:
                print(json.dumps(dict(event='preparePublication',requiredPreviewShaderIDs=[])),flush=True)
                while not (job/'send-fault').exists():time.sleep(.005)
                print(json.dumps(dict(event='failure',failureKind='supervision',message='Recorded fault during preparation')),flush=True)
                raise SystemExit(7)
            print(json.dumps(dict(event='clarification',question='Choose output',options=['A','B'])),flush=True)
            raise SystemExit(0)
        \(original)
        """.write(to: f.script, atomically: true, encoding: .utf8)
        let request = ShaderRequest(prompt: "Keep work", context: try context())
        _ = try await f.service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let job = f.root.appendingPathComponent(request.id.uuidString)
        await f.service.activateScheduling(); await f.service.resume(); try await waitFor { await gate.entered }
        try Data().write(to: job.appendingPathComponent("send-fault"))
        try await waitFor { !RequestProcessIdentity.evidenceExists(job.appendingPathComponent("process.json")) }
        await gate.release()
        try await waitFor { await f.service.allJobs().first?.stage == .awaitingClarification }
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("attempts"), encoding: .utf8), "2")
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("owned-patch")), Data("keep exact unpublished bytes\r\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        await f.service.suspend()
    }

    func testUnexplainedPostLaunchExitRetriesOnceWithoutDiscard() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import sys
        from pathlib import Path
        job=Path(sys.argv[3])
        if sys.argv[1]=='discard':(job/'cleanup-started').touch();raise SystemExit(0)
        counter=job/'attempts';counter.write_text(str(int(counter.read_text())+1 if counter.exists() else 1))
        (job/'owned-patch').write_bytes(b'keep patch')
        raise SystemExit(7)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Preserve unexpected exit", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let job = root.appendingPathComponent(request.id.uuidString)
        await service.resume(); try await waitFor { (try? RequestWorkerOperation.read(in: job)?.phase) == .paused }
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("attempts"), encoding: .utf8), "2")
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("owned-patch")), Data("keep patch".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        await service.suspend()
    }

    func testHealthyAutomaticRetryAcceptsQueuedRequestWithoutLaunchingIt() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3]);counter=job/'attempts';n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
        if n==1:
            print(json.dumps(dict(event='failure',failureKind='supervision',message='Original fault')),flush=True);raise SystemExit(1)
        (job/'retry-started').touch()
        while not (job/'release').exists():time.sleep(.005)
        print(json.dumps(dict(event='clarification',question='Choose output',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Retry", context: try context()), second = ShaderRequest(prompt: "Queue", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "A")
        let job = root.appendingPathComponent(first.id.uuidString)
        await service.resume(); try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("retry-started").path) }
        let reply = try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "B")
        XCTAssertTrue(reply.enabled); XCTAssertEqual(reply.jobs.first?.stage, .queued)
        let recoveries = await service.recoveryStatuses(); XCTAssertTrue(recoveries.contains { $0.isRetrying && $0.isRunning })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(second.id.uuidString + "/attempts").path))
        await service.suspend(); try Data().write(to: job.appendingPathComponent("release"))
    }

    func testPublicationWaitsForOwnedAutomaticRetryBeforePreparing() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3])
        if sys.argv[1]=='publication':
            (job/'publication-reached').touch()
            print(json.dumps(dict(event='failure',message='Publication reached after retry')),flush=True);raise SystemExit(1)
        counter=job/'attempts';n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
        if n==1:
            print(json.dumps(dict(event='failure',failureKind='supervision',message='Original fault')),flush=True);raise SystemExit(1)
        (job/'retry-started').touch()
        while not (job/'release').exists():time.sleep(.005)
        print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script), request = ShaderRequest(prompt: "Retry", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "A")
        let job = root.appendingPathComponent(request.id.uuidString)
        await service.resume(); try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("retry-started").path) }
        let publication = Task { try await service.ensurePublication(force: true) }
        addTeardownBlock { publication.cancel(); try? Data().write(to: job.appendingPathComponent("release")); await service.suspend() }
        try await waitFor { await service.pendingPublicationWaiterCount == 1 }
        let recoveries = await service.recoveryStatuses(); XCTAssertTrue(recoveries.contains { $0.isRetrying && $0.isRunning })
        try Data().write(to: job.appendingPathComponent("release"))
        do { try await publication.value; XCTFail("Fixture publication succeeded") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Publication reached after retry")); XCTAssertFalse(error.localizedDescription.contains("needs checkout recovery")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("publication/publication-reached").path))
        await service.suspend()
    }

    func testPublicationWaitsDuringExplicitJournalRecovery() async throws {
        let (rawRoot, script) = try recoveryFixture(), root = URL(fileURLWithPath: RequestPaths.canonical(rawRoot))
        let gate = RequestPreparationGate(), journal = root.appendingPathComponent("recovering")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        var store = RequestRecoveryStore(); store.legacyMigrationComplete = true
        store.entries[journal.path] = .init(journal: journal.path, disposition: .retainResult, message: "Recovering retained result")
        try store.encoded().write(to: root.appendingPathComponent("recovery.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, reconcileWorker: { if $0.lastPathComponent == "recovering" { await gate.hold() } })
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path))
        let retry = Task { try await service.retryReconciliation() }
        addTeardownBlock { retry.cancel(); await gate.release(); _ = try? await retry.value; await service.suspend() }
        try await waitFor { await gate.entered }
        let publication = Task { try await service.ensurePublication(force: true) }
        addTeardownBlock { publication.cancel(); _ = try? await publication.value }
        try await waitFor { await service.pendingPublicationWaiterCount == 1 }
        await gate.release(); try await retry.value
        let count = await service.pendingPublicationWaiterCount; XCTAssertEqual(count, 1)
        publication.cancel(); do { try await publication.value; XCTFail("Cancelled publication succeeded") } catch is CancellationError {}
    }

    func testPendingPublicationWaitsForHealthyTransferWithWaitingRequest() async throws {
        let f = try await publicationRecoveryFixture()
        let original = try String(contentsOf: f.script, encoding: .utf8)
        try ("""
        import json,sys
        if sys.argv[1]=='run':
            print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)
            raise SystemExit(0)
        """ + "\n" + original).write(to: f.script, atomically: true, encoding: .utf8)
        let old = TrustedBackendFixture(nil).coordinator()
        _ = try await old.register(TrustedOwnerRecorder().owner(service: f.service)).value()
        let request = ShaderRequest(prompt: "Wait for input", context: try context())
        _ = try await f.service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "B")
        await f.service.activateScheduling(); await f.service.resume()
        try await waitFor { await f.service.allJobs().first?.stage == .awaitingClarification }
        try await waitFor { !(await f.service.hasActiveCheckoutWork) }
        let backend = TrustedBackendFixture(nil), gate = TrustedReadGate(); backend.gateReads(gate)
        addTeardownBlock { gate.release(); await f.service.suspend() }
        let next = backend.coordinator(), moving = try await next.register(TrustedOwnerRecorder().owner(service: f.service))
        addTeardownBlock { moving.completion.cancel(); gate.release() }
        try await waitFor { gate.entered }
        let publication = Task { try await f.service.ensurePublication(force: true) }
        addTeardownBlock { publication.cancel(); gate.release() }
        try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("publication/publication-count").path))
        gate.release()
        guard case .accepted = try await moving.value() else { return XCTFail("Healthy transfer superseded") }
        try await publication.value
        let status = await f.service.publicationStatus(); XCTAssertNotNil(status)
        let jobs = await f.service.allJobs(); XCTAssertEqual(jobs.first?.stage, .awaitingClarification)
    }

    func testHealthyPublicationCanContinueThroughAuthorityTransfer() async throws {
        let f = try await publicationRecoveryFixture()
        let original = try String(contentsOf: f.script, encoding: .utf8)
        try original.replacingOccurrences(of: "if mode=='publication':", with: """
        if mode=='publication':
            (job/'started').touch()
            while not (job/'release').exists(): time.sleep(.005)
        """).write(to: f.script, atomically: true, encoding: .utf8)
        let old = TrustedBackendFixture(nil).coordinator(), next = TrustedBackendFixture(nil).coordinator()
        _ = try await old.register(TrustedOwnerRecorder().owner(service: f.service)).value()
        await f.service.resume(); let publication = Task { try await f.service.ensurePublication(force: true) }
        let job = f.root.appendingPathComponent("publication")
        addTeardownBlock { publication.cancel(); try? Data().write(to: job.appendingPathComponent("release")); await f.service.suspend() }
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("started").path) }
        guard case .accepted = try await next.register(TrustedOwnerRecorder().owner(service: f.service)).value() else { return XCTFail("Healthy publication transfer superseded") }
        try Data().write(to: job.appendingPathComponent("release")); try await publication.value
        let status = await f.service.publicationStatus(); XCTAssertNotNil(status)
        await f.service.suspend()
    }

    func testCancelledInitialVerifyAllowsChangedRepositoryOrPython() async throws {
        for changeRepository in [true, false] {
            let (root, script) = try recoveryFixture(), gate = RequestPreparationGate()
            let setup = root.appendingPathComponent("setup")
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, waitForWorker: { process in
                    try await process.waitForExit()
                    await gate.hold()
                })
            let original = ShaderRequestConfiguration(repository: root.path)
            try await service.initialize(configuration: original)
            let verifying = Task { try await service.verify(configuration: original) }
            defer { verifying.cancel(); Task { await gate.release() } }
            try await waitFor { await gate.entered }
            let cancelled = try XCTUnwrap(RequestWorkerOperation.read(in: setup))
            XCTAssertEqual(cancelled.phase, .initial)
            verifying.cancel(); await gate.release()
            do { try await verifying.value; XCTFail("Cancelled Verify succeeded") } catch is CancellationError {}
            XCTAssertEqual(try RequestWorkerOperation.read(in: setup)?.phase, .complete)
            let acceptedBeforeRetry = await service.configurationValue()
            XCTAssertEqual(acceptedBeforeRetry, original)

            var replacement = original
            if changeRepository {
                let folder = root.appendingPathComponent("other")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                replacement.repository = folder.path
            } else {
                let python = root.appendingPathComponent("python3")
                try FileManager.default.createSymbolicLink(atPath: python.path, withDestinationPath: original.python)
                replacement.python = python.path
            }
            try await service.verify(configuration: replacement)
            let accepted = await service.configurationValue()
            XCTAssertEqual(accepted.repository, RequestPaths.canonical(URL(fileURLWithPath: replacement.repository)))
            XCTAssertEqual(accepted.python, replacement.python); XCTAssertTrue(accepted.enabled)
            let completed = try XCTUnwrap(RequestWorkerOperation.read(in: setup))
            XCTAssertEqual(completed.phase, .complete); XCTAssertNotEqual(completed.id, cancelled.id)
            XCTAssertEqual(try RequestWorkerOperation.expectedID(in: setup), completed.id)
            let recoveries = await service.recoveryStatuses(); XCTAssertTrue(recoveries.isEmpty)
        }
    }

    func testDetachedAcknowledgementSurvivesDeletionAndReverificationAcrossAliases() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Detach", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let gitdir = try initializeRecoveryGit(root)
        let job = root.appendingPathComponent(request.id.uuidString), alias = root.appendingPathComponent("job-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: job)
        let marker = gitdir.appendingPathComponent("holodeck-request-owner.json")
        try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": alias.path]).write(to: marker)
        try await initial.detachCheckout(.request(request.id))
        try await initial.deleteFinished(request.id)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        let disabled = await service.configurationValue()
        XCTAssertFalse(disabled.enabled)
        // The actual Python setup suite covers lease, dirty, foreign and failed-check rejection.
        // Here the bridge must forward durable authorization after the creative record is gone.
        try """
        import json,sys
        from pathlib import Path
        config=json.loads(Path(sys.argv[2]).read_text()); proof=config['detachedOwner']
        marker=Path(config['repository'])/'.git/holodeck-request-owner.json'
        owner=json.loads(marker.read_text())
        assert owner['id']==proof['requestID']
        assert Path(owner['directory']).resolve()==Path(proof['directory']).resolve()
        marker.unlink()
        print(json.dumps({'event':'preflight'}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        try await service.verify(configuration: .init(repository: root.path, enabled: false))
        let enabled = await service.configurationValue()
        XCTAssertTrue(enabled.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let restarted = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        try await restarted.initialize(configuration: .init())
        let reloaded = await restarted.configurationValue(), jobs = await restarted.allJobs()
        XCTAssertTrue(reloaded.enabled)
        XCTAssertTrue(jobs.isEmpty)
    }

    func testCheckoutOwnerCleanupPrecedesOlderPendingJobAndSurvivesDetach() async throws {
        for detach in [false, true] {
            let (root, script) = try recoveryFixture(), initial = try await recoveryService(root, script: script, enabled: false)
            // Accept requests while suspended, then disable scheduling in the restarted service.
            try await initial.start(configuration: .init(repository: root.path, enabled: true))
            let older = ShaderRequest(prompt: "Older cleanup", context: try context()), owner = ShaderRequest(prompt: "Owner", context: try context())
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: older), deviceID: "B")
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: owner), deviceID: "A")
            let journal = root.appendingPathComponent("journal.json")
            var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
            for index in records.indices {
                var status = try XCTUnwrap(records[index]["status"] as? [String: Any]); status["stage"] = "failed"
                records[index]["status"] = status
                records[index]["cleanupPending"] = (status["id"] as? String) == older.id.uuidString
            }
            try JSONSerialization.data(withJSONObject: records).write(to: journal, options: .atomic)
            let gitdir = try initializeRecoveryGit(root), ownerJob = root.appendingPathComponent(owner.id.uuidString)
            let marker = gitdir.appendingPathComponent("holodeck-request-owner.json")
            try JSONSerialization.data(withJSONObject: ["id": owner.id.uuidString, "directory": ownerJob.path]).write(to: marker)
            if detach { try Data().write(to: ownerJob.appendingPathComponent("fail-cleanup")) }
            var source = try String(contentsOf: script, encoding: .utf8)
            source = source.replacingOccurrences(of: "emit('discarded'); raise SystemExit(0)", with: """
            marker=job.parent/'.git/holodeck-request-owner.json'
                if marker.exists():
                    assert json.loads(marker.read_text())['id']==job.name, 'Foreign checkout owner'
                    marker.unlink()
                with (job.parent/'cleanup-order').open('a') as log: log.write(job.name+'\\n')
                emit('discarded'); raise SystemExit(0)
            """)
            try source.write(to: script, atomically: true, encoding: .utf8)
            let service = try await recoveryService(root, script: script, enabled: false)
            await service.resume()
            if detach {
                try await waitFor { await service.recoveryStatuses().contains { $0.id == owner.id && $0.message.contains("Fixture cleanup") } }
                try await service.detachCheckout(.request(owner.id))
                let pending = await service.hasPendingCleanup()
                XCTAssertFalse(pending); XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
            } else {
                try await waitFor { !(await service.hasPendingCleanup()) }
                let order = try String(contentsOf: root.appendingPathComponent("cleanup-order"), encoding: .utf8).split(separator: "\n").map(String.init)
                XCTAssertEqual(order, [owner.id.uuidString, older.id.uuidString])
            }
        }
    }

    func testInterruptedOwnerResumesInsteadOfCleaningWhenAnotherJobNeedsCleanup() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root, script: script)
        let owner = ShaderRequest(prompt: "Interrupted", context: try context()), other = ShaderRequest(prompt: "Parked", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: owner), deviceID: "A")
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: other), deviceID: "B")
        let journal = root.appendingPathComponent("journal.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        for i in records.indices {
            var status = try XCTUnwrap(records[i]["status"] as? [String: Any])
            if status["id"] as? String == other.id.uuidString { status["stage"] = "awaitingClarification"; records[i]["status"] = status }
        }
        try JSONSerialization.data(withJSONObject: records).write(to: journal)
        try JSONEncoder().encode(owner.id).write(to: root.appendingPathComponent("active.json"))
        let service = try await recoveryService(root, script: script)
        addTeardownBlock { try? await service.detachCheckout(.request(owner.id)) }
        let job = root.appendingPathComponent(owner.id.uuidString)
        try Data("unpublished work".utf8).write(to: job.appendingPathComponent("owned-patch"))
        try await service.revoke("B"); await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("worker-started").path) }
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("owned-patch"), encoding: .utf8), "unpublished work")
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        let statuses = await service.allJobs()
        XCTAssertEqual(statuses.first { $0.id == owner.id }?.stage, .implementing)
    }

    func testCompletedWorkerCannotSignalReusedProcessGroup() async throws {
        let (root, _) = try recoveryFixture(), script = root.appendingPathComponent("completed.py")
        try "import json; print(json.dumps({'event':'done'}),flush=True)".write(to: script, atomically: true, encoding: .utf8)
        let probe = RequestSignalProbe()
        let worker = RequestWorkerProcess(script: script, groups: .init(signal: { probe.signal($0, $1) }))
        for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("completed")) {}
        try await worker.waitForExit()
        worker.stop(); worker.stop()
        XCTAssertEqual(probe.signalCount, 0)
    }

    func testReconciliationFailureIsVisibleWithoutJobsAndCanRetry() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script, enabled: false)
        let setup = root.appendingPathComponent("setup")
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        let marker = setup.appendingPathComponent("process.json")
        try JSONSerialization.data(withJSONObject: ["pid": 99999, "script": script.path, "directory": root.appendingPathComponent("foreign").path]).write(to: marker)
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation } }
        try FileManager.default.removeItem(at: marker)
        try await service.retryReconciliation()
        let status = await service.recoveryStatuses()
        XCTAssertTrue(status.isEmpty)
    }

    func testSetupJoiningScheduledReconciliationReceivesTheCurrentFailure() async throws {
        let (root, script) = try recoveryFixture(), gate = ReconciliationRetryGate()
        let launched = root.appendingPathComponent("unexpected-worker")
        try "from pathlib import Path; Path(\(String(reflecting: launched.path))).touch()"
            .write(to: script, atomically: true, encoding: .utf8)
        let config = ShaderRequestConfiguration(repository: root.path)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: script, reconcileWorker: { try await gate.reconcile($0) })
        addTeardownBlock { await gate.release(); await service.suspend() }
        try await service.start(configuration: config)
        try await waitFor { await gate.entered }
        let verification = Task { try await service.verify(configuration: config) }
        defer { Task { await gate.release() }; verification.cancel() }
        try await waitFor { await !service.canDisableRequests() }
        await gate.release()
        do { try await verification.value; XCTFail("Setup verification proceeded after failed reconciliation") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Old failed reconciliation")) }
        let status = await service.recoveryStatuses()
        XCTAssertEqual(status.filter { $0.kind == .reconciliation }.count, 1)
        XCTAssertTrue(status.contains { $0.message.contains("Old failed reconciliation") })
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(launched))
    }

    func testVerifySetupLeavesSavedRecoveryRepairUntouched() async throws {
        let (root, script) = try recoveryFixture(); _ = try initializeRecoveryGit(root)
        let configuration = ShaderRequestConfiguration(repository: root.path)
        let setup = root.appendingPathComponent("setup"), key = RequestPaths.canonical(setup)
        let original = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: setup)
        let repair = RequestRecoveryStore.MaintenanceRepair(operation: original, configuration: configuration)
        var entry = RequestRecoveryStore.Entry(journal: key, configuration: configuration, disposition: .resume, message: "Saved repair")
        entry.maintenanceRepair = repair
        var store = RequestRecoveryStore(); store.entries[key] = entry
        let recoveryFile = root.appendingPathComponent("recovery.json")
        try JSONEncoder().encode(store).write(to: recoveryFile)
        let service = try await recoveryService(root, script: script, enabled: false)
        addTeardownBlock { await service.suspend() }
        let before = try Data(contentsOf: recoveryFile), statistics = await service.persistenceStatistics()

        for _ in 0..<2 {
            do { try await service.verify(configuration: configuration); XCTFail("Verify Setup bypassed the saved repair") }
            catch { XCTAssertEqual(error.localizedDescription, "A saved recovery repair is pending. Choose Retry Recovery to finish it.\n" + key) }
        }

        let after = await service.persistenceStatistics()
        XCTAssertEqual(after["metadataEncodings"], statistics["metadataEncodings"])
        XCTAssertEqual(try Data(contentsOf: recoveryFile), before)
        XCTAssertEqual(try RequestWorkerOperation.read(in: setup)?.id, original.id)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(setup.appendingPathComponent("recovery-diagnostic.log")))
        try await service.retryReconciliation(replayTrusted: false)
        let remaining = await service.recoveryStatuses()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(try RequestWorkerOperation.read(in: setup)?.id, repair.replacementID)
    }

    func testFullReconciliationRetainsBothEntriesWhenRemovalWriteFails() async throws {
        for failAfterReplacement in [false, true] {
            let (root, script) = try recoveryFixture()
            let configuration = ShaderRequestConfiguration(repository: root.path)
            var store = RequestRecoveryStore()
            for name in ["setup", "publication"] {
                let journal = RequestPaths.canonical(root.appendingPathComponent(name))
                store.entries[journal] = .init(journal: journal, configuration: configuration, disposition: .retainResult, message: "Retain \(name)")
            }
            let ids = Set(store.entries.values.map(\.id))
            let recoveryFile = root.appendingPathComponent("recovery.json"), fault = root.appendingPathComponent("fail-removal")
            try JSONEncoder().encode(store).write(to: recoveryFile)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, recoveryWriter: { bytes, file in
                    let proposed = try JSONDecoder().decode(RequestRecoveryStore.self, from: bytes)
                    if proposed.entries.isEmpty, RequestProcessIdentity.evidenceExists(fault) {
                        try FileManager.default.removeItem(at: fault)
                        if failAfterReplacement { try RequestJournalWriter.write(bytes, to: file) }
                        throw POSIXError(.ENOSPC)
                    }
                    try RequestJournalWriter.write(bytes, to: file)
                })
            addTeardownBlock { await service.suspend() }
            await service.suspend()
            try await service.initialize(configuration: configuration)
            try Data().write(to: fault)

            do { try await service.retryReconciliation(replayTrusted: false); XCTFail("Recovery accepted a failed removal write") }
            catch { XCTAssertTrue(error.localizedDescription.contains("Storage recovery required")) }

            XCTAssertFalse(RequestProcessIdentity.evidenceExists(fault))
            let live = await service.recoveryStatuses()
            XCTAssertEqual(Set(live.filter { $0.kind == .reconciliation }.map(\.id)), ids)
            let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertEqual(Set(saved.entries.values.map(\.id)), ids)
            try await service.retryReconciliation(replayTrusted: false)
            let remaining = await service.recoveryStatuses()
            XCTAssertTrue(remaining.isEmpty)
            let finished = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertTrue(finished.entries.isEmpty)
        }
    }

    func testSupersededRecoveryRestoresNonDetachRowsAfterReplacement() async throws {
        let (root, script) = try recoveryFixture()
        let initial = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Detach a different checkout", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await initial.cancelQueued(request.id)
        let otherCheckout = ShaderRequestConfiguration(repository: root.appendingPathComponent("other-checkout").path)
        var store = RequestRecoveryStore()
        for name in ["setup", "publication"] {
            let journal = RequestPaths.canonical(root.appendingPathComponent(name))
            store.entries[journal] = .init(journal: journal, configuration: otherCheckout, disposition: .retainResult, message: "Retain \(name)")
        }
        let recoveryFile = root.appendingPathComponent("recovery.json")
        try JSONEncoder().encode(store).write(to: recoveryFile)
        let gate = HeldRecoveryWriter(empty: true, failAfterReplacement: true)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: script, recoveryWriter: { try gate.write($0, $1) })
        addTeardownBlock { gate.release(); await service.suspend() }
        await service.suspend()
        try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        gate.arm()
        let retry = Task { try await service.retryReconciliation(replayTrusted: false) }
        defer { gate.release(); retry.cancel() }
        try await waitFor { gate.entered }
        let replaced = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertTrue(replaced.entries.isEmpty)

        let detach = Task { try await service.detachCheckout(.request(request.id)) }
        defer { detach.cancel() }
        try await waitFor { await service.recoveryStatuses().contains { $0.requestID == request.id && $0.disposition == .detach } }
        gate.release()
        do { try await retry.value; XCTFail("Superseded recovery succeeded") } catch {}
        do { try await detach.value; XCTFail("Detach accepted a storage fault") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Storage recovery required")) }

        let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        let restarted = try await recoveryService(root, script: script)
        addTeardownBlock { await restarted.suspend() }
        let reloaded = await restarted.recoveryStatuses()
        for (journal, entry) in store.entries {
            XCTAssertEqual(saved.entries[journal]?.id, entry.id)
            XCTAssertEqual(saved.entries[journal]?.disposition, .retainResult)
            XCTAssertEqual(reloaded.first { $0.id == entry.id }?.disposition, .retainResult)
        }
    }

    func testFailedReconciliationSaveUsesLiveSourceAfterRecoveryEntryChanges() async throws {
        for replaceEntry in [false, true] {
            let gate = HeldRecoveryWriter(failureOnRelease: RequestPersistence.MetadataAdmission.Unavailable())
            let f = try await publicationRecoveryFixture(reconcile: { journal in
                let marker = journal.appendingPathComponent("fail-reconciliation-once")
                if RequestProcessIdentity.evidenceExists(marker) {
                    try FileManager.default.removeItem(at: marker)
                    throw ShaderRequestError.unavailable("Obsolete reconciliation failure")
                }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            }, recoveryWriter: { try gate.write($0, $1) })
            addTeardownBlock { gate.release(); await f.service.suspend() }
            let setup = f.root.appendingPathComponent("setup"), key = RequestPaths.canonical(setup)
            try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
            try JSONEncoder().encode(await f.service.configurationValue()).write(to: setup.appendingPathComponent("configuration.json"))
            try Data().write(to: setup.appendingPathComponent("fail-reconciliation-once"))
            gate.arm()
            let publication = Task { try await f.service.ensurePublication(force: true) }
            let backstop = Task { try await Task.sleep(for: .seconds(8)); publication.cancel() }
            defer { backstop.cancel(); publication.cancel(); gate.release() }
            try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
            await f.service.resume()
            try await waitFor { gate.entered }

            // An accepted recovery snapshot can replace the observed row while the save is suspended.
            let recoveryFile = f.root.appendingPathComponent("recovery.json")
            let configuration = await f.service.configurationValue()
            let replacement = RequestRecoveryStore.Entry(journal: key, configuration: configuration,
                disposition: .retainResult, message: "Replacement recovery row")
            var store = RequestRecoveryStore()
            if replaceEntry { store.entries[key] = replacement }
            let generation = await f.service.recoveryRevision
            await f.service.applyPersistenceReceipt(.init(revision: 0, recovery: [recoveryFile: .init(store: store, generation: generation)]))
            gate.release()

            if replaceEntry {
                let failure = try await recoveryFailure(publication)
                XCTAssertTrue(failure.message.contains(replacement.message))
                let rows = await f.service.recoveryStatuses()
                XCTAssertEqual(rows.filter { $0.kind == .reconciliation }.map(\.id), [replacement.id])
                XCTAssertEqual(rows.first { $0.id == replacement.id }?.message, replacement.message)
                try await f.service.detachCheckout(.recovery(replacement.id))
            } else { try await publication.value }
            var updates = await f.service.publicationUpdates().makeAsyncIterator()
            let settled = await updates.next()
            XCTAssertNil(settled?.unresolvedFailure)
            let log = try String(contentsOf: setup.appendingPathComponent("recovery-diagnostic.log"), encoding: .utf8)
            XCTAssertTrue(log.contains("Obsolete reconciliation failure"))
            XCTAssertTrue(log.contains("Recovery state could not be saved"))
        }
    }

    func testReconciliationFailureWaitsForNewerDiagnosticSaveBeforeSettlingPublication() async throws {
        for failNewerSave in [false, true] {
            let firstSave = RequestPreparationGate()
            let newerWrite = HeldRecoveryWriter(failureOnRelease: failNewerSave ? POSIXError(.ENOSPC) : nil)
            let f = try await publicationRecoveryFixture(reconcile: { journal in
                if journal.lastPathComponent == "setup" { throw ShaderRequestError.unavailable("First checkout diagnosis") }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            }, recoveryWriter: { try newerWrite.write($0, $1) }, afterRecoveryDiagnosticSave: { await firstSave.hold() })
            let owner = f.service.retainOwner()
            addTeardownBlock { await firstSave.release(); newerWrite.release(); owner.release(); await f.service.suspend() }
            let setup = f.root.appendingPathComponent("setup")
            let configuration = await f.service.configurationValue()
            let publication = Task { try await f.service.ensurePublication(force: true) }
            defer { publication.cancel(); newerWrite.release() }
            try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
            await f.service.resume()
            try await waitFor { await firstSave.entered }
            let initial = await f.service.recoveryStatuses().first { $0.kind == .reconciliation }
            let entryID = try XCTUnwrap(initial?.id)
            XCTAssertTrue(initial?.isRunning == true)

            newerWrite.arm()
            let newerSave = Task { await f.service.appendRecoveryFailure(journal: setup, configuration: configuration,
                error: ShaderRequestError.unavailable("Newer checkout diagnosis")) }
            defer { newerSave.cancel() }
            try await waitFor { newerWrite.entered }
            await firstSave.release()
            try await waitFor { await f.service.recoveryStatuses().contains { $0.id == entryID && !$0.isRunning } }

            let pending = await f.service.pendingPublicationWaiterCount
            XCTAssertEqual(pending, 1)
            var events = await f.service.publicationUpdates().makeAsyncIterator()
            let held = await events.next()
            XCTAssertNil(held?.unresolvedFailure)

            newerWrite.release()
            let failure = try await recoveryFailure(publication)
            await newerSave.value
            if failNewerSave {
                XCTAssertTrue(failure.message.contains("Storage recovery required"), failure.message)
                XCTAssertFalse(failure.message.contains("First checkout diagnosis"), failure.message)
            } else {
                let settled = await f.service.recoveryStatuses().first { $0.id == entryID }
                let diagnosis = try XCTUnwrap(settled?.message)
                XCTAssertTrue(diagnosis.contains("Newer checkout diagnosis"), diagnosis)
                XCTAssertEqual(failure.message, "Library preparation needs checkout recovery: " + diagnosis)
            }
        }
    }

    func testReconciliationFailureKeepsItsSourceWhileAnotherJournalIsSaving() async throws {
        let firstSave = RequestPreparationGate()
        let otherWrite = HeldRecoveryWriter()
        let f = try await publicationRecoveryFixture(reconcile: { journal in
            if journal.lastPathComponent == "setup" { throw ShaderRequestError.unavailable("First checkout diagnosis") }
            try RequestWorkerProcess.reconcileOrphan(in: journal)
        }, recoveryWriter: { try otherWrite.write($0, $1) }, afterRecoveryDiagnosticSave: { await firstSave.hold() })
        let owner = f.service.retainOwner()
        addTeardownBlock { await firstSave.release(); otherWrite.release(); owner.release(); await f.service.suspend() }
        let publication = Task { try await f.service.ensurePublication(force: true) }
        defer { publication.cancel(); otherWrite.release() }
        try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
        await f.service.resume()
        try await waitFor { await firstSave.entered }

        let configuration = await f.service.configurationValue()
        let other = f.root.appendingPathComponent("other")
        otherWrite.arm()
        let unrelatedSave = Task { await f.service.appendRecoveryFailure(journal: other, configuration: configuration,
            error: ShaderRequestError.unavailable("Unrelated checkout diagnosis")) }
        defer { unrelatedSave.cancel() }
        try await waitFor { otherWrite.entered }
        await firstSave.release()
        try await waitFor { await f.service.pendingPublicationWaiterCount == 0 }

        let failure = try await recoveryFailure(publication)
        XCTAssertTrue(failure.message.contains("First checkout diagnosis"), failure.message)
        XCTAssertFalse(failure.message.contains("Unrelated checkout diagnosis"), failure.message)
        let log = try String(contentsOf: f.root.appendingPathComponent("setup/recovery-diagnostic.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("First checkout diagnosis"))
        otherWrite.release()
        await unrelatedSave.value
    }

    func testPublicationWaitsForTheSameEntriesDiagnosticLogAttempt() async throws {
        for obstructLog in [false, true] {
            let firstSave = RequestPreparationGate(), append = RequestPreparationGate()
            let newerMessage = "Newer setup diagnosis"
            let f = try await publicationRecoveryFixture(reconcile: { journal in
                if journal.lastPathComponent == "setup" { throw ShaderRequestError.unavailable("First checkout diagnosis") }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            }, beforeRecoveryDiagnosticLog: { detail in
                if detail == newerMessage { await append.hold() }
            }, afterRecoveryDiagnosticSave: { await firstSave.hold() })
            let owner = f.service.retainOwner()
            addTeardownBlock { await firstSave.release(); await append.release(); owner.release(); await f.service.suspend() }
            let publication = Task { try await f.service.ensurePublication(force: true) }
            defer { publication.cancel() }
            try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
            await f.service.resume()
            try await waitFor { await firstSave.entered }

            let setup = f.root.appendingPathComponent("setup")
            let log = setup.appendingPathComponent("recovery-diagnostic.log")
            let configuration = await f.service.configurationValue()
            let save = Task { await f.service.appendRecoveryFailure(journal: setup, configuration: configuration,
                error: ShaderRequestError.unavailable(newerMessage)) }
            defer { save.cancel() }
            try await waitFor { await append.entered }
            if obstructLog {
                try FileManager.default.removeItem(at: log)
                try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
            }
            await firstSave.release()
            try await waitFor { await f.service.recoveryStatuses().contains { $0.kind == .reconciliation && !$0.isRunning } }
            let pending = await f.service.pendingPublicationWaiterCount
            XCTAssertEqual(pending, 1)
            await append.release()
            try await waitFor { await f.service.pendingPublicationWaiterCount == 0 }
            let failure = try await recoveryFailure(publication)
            XCTAssertTrue(failure.message.contains(newerMessage), failure.message)
            if !obstructLog { XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains(newerMessage)) }
            await save.value
        }
    }

    func testAcknowledgedDiagnosticSaveDoesNotRepublishLateMetadataWarning() async throws {
        let warning = "Request metadata could not be saved:"
        for acknowledgeBeforeFailure in [true, false] {
            let (root, script) = try recoveryFixture()
            let journal = root.appendingPathComponent("setup")
            let metadata = root.appendingPathComponent("journal.json")
            let recovery = root.appendingPathComponent("recovery.json")
            let unavailable = RequestPersistence.MetadataAdmission.Unavailable()
            let journalWrite = DraftReplacementGate(failureOnRelease: unavailable)
            let logAppend = RequestPreparationGate()
            let configuration = ShaderRequestConfiguration(repository: root.path)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, beforePersistenceReplacement: { try journalWrite.before($0) },
                beforeStartupFinalization: { throw unavailable }, beforeRecoveryDiagnosticLog: { _ in await logAppend.hold() })
            addTeardownBlock { journalWrite.release(); await logAppend.release(); await service.suspend() }
            await service.suspend()
            try await service.initialize(configuration: configuration)
            journalWrite.arm(metadata)
            let diagnostic = "Checkout needs recovery"
            let save = Task { await service.appendRecoveryFailure(journal: journal, configuration: configuration,
                error: ShaderRequestError.unavailable(diagnostic)) }
            defer { save.cancel(); journalWrite.release() }
            try await waitFor { journalWrite.entered }

            let store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recovery))
            let entry = try XCTUnwrap(store.entries[RequestPaths.canonical(journal)])
            let generation = await service.recoveryRevision
            let receipt = RequestPersistence.CommitReceipt(revision: 1,
                recovery: [recovery: .init(store: store, generation: generation)], includedFiles: [recovery, metadata])
            var updates = await service.localUpdates().makeAsyncIterator()
            let initial = await updates.next()
            XCTAssertEqual(initial?.recoveries.first { $0.id == entry.id }?.message, diagnostic)
            if acknowledgeBeforeFailure {
                await service.acknowledgeRecoveryDiagnosticSaves(receipt)
                let acknowledged = await updates.next()
                XCTAssertEqual(acknowledged?.recoveries.first { $0.id == entry.id }?.message, diagnostic)
            }

            journalWrite.release()
            try await waitFor { await logAppend.entered }
            let update = await updates.next()
            let message = try XCTUnwrap(update?.recoveries.first { $0.id == entry.id }?.message)
            XCTAssertEqual(message.contains(warning), !acknowledgeBeforeFailure)
            await logAppend.release()
            await save.value

            let log = try String(contentsOf: journal.appendingPathComponent("recovery-diagnostic.log"), encoding: .utf8)
            XCTAssertTrue(log.contains(warning))
            if !acknowledgeBeforeFailure {
                await service.acknowledgeRecoveryDiagnosticSaves(receipt)
                let cleared = await updates.next()
                XCTAssertEqual(cleared?.recoveries.first { $0.id == entry.id }?.message, diagnostic)
            }
            let current = await service.recoveryStatuses().first { $0.id == entry.id }
            XCTAssertEqual(current?.message, diagnostic)
        }
    }

    func testRevokedCleanupWaitsForEachDiagnosticSaveToBeAcknowledged() async throws {
        let f = try await revokedCleanupFixture(includeSecondRevokedRequest: true)
        let first = f.revoked, second = try XCTUnwrap(f.unrelated)
        let firstKey = RequestPaths.canonical(first), secondKey = RequestPaths.canonical(second)
        let recoveryFile = f.root.appendingPathComponent("recovery.json"), journalFile = f.root.appendingPathComponent("journal.json")
        var store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        store.entries[firstKey]?.appendDiagnostic("Recovery state could not be saved: obsolete warning")
        store.entries[firstKey]?.appendDiagnostic("Earlier checkout diagnostic")
        try JSONEncoder().encode(store).write(to: recoveryFile)
        let firstID = try XCTUnwrap(store.entries[firstKey]?.id), secondID = try XCTUnwrap(store.entries[secondKey]?.id)
        let gate = HeldRecoveryWriter(failureOnRelease: RequestPersistence.MetadataAdmission.Unavailable())
        let reconciliation = RequestPreparationGate()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: f.root.appendingPathComponent("catalog")),
            directory: f.root, workerScript: f.script, reconcileWorker: { journal in
                if RequestPaths.canonical(journal) == firstKey { await reconciliation.hold() }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            }, recoveryWriter: { try gate.write($0, $1) })
        let owner = service.retainOwner()
        addTeardownBlock { gate.release(); gate.release(); await reconciliation.release(); owner.release(); await service.suspend() }
        await service.suspend()
        try await service.initialize(configuration: f.configuration)
        let baseline = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        let olderGeneration = await service.recoveryRevision
        XCTAssertFalse(baseline.entries[firstKey]?.message.contains("obsolete warning") ?? true)
        XCTAssertTrue(baseline.entries[firstKey]?.message.contains("Earlier checkout diagnostic") ?? false)

        gate.arm()
        let appendFirst = Task { await service.appendRecoveryFailure(journal: first, configuration: f.configuration,
            error: ShaderRequestError.unavailable("First recovery failed")) }
        defer { appendFirst.cancel(); gate.release() }
        try await waitFor { gate.entered }
        gate.arm()
        let appendSecond = Task { await service.appendRecoveryFailure(journal: second, configuration: f.configuration,
            error: ShaderRequestError.unavailable("Second recovery failed")) }
        defer { appendSecond.cancel(); gate.release() }
        try await waitFor { await service.recoveryStatuses().contains { $0.id == secondID && $0.message.contains("Second recovery failed") } }
        gate.release()
        gate.release()
        await appendFirst.value
        await appendSecond.value

        let saveError = "Recovery state could not be saved: "
        var rows = await service.recoveryStatuses()
        XCTAssertTrue(rows.first { $0.id == firstID }?.message.contains(saveError) ?? false)
        XCTAssertTrue(rows.first { $0.id == secondID }?.message.contains(saveError) ?? false)
        XCTAssertTrue(rows.first { $0.id == firstID }?.message.contains("First recovery failed") ?? false)
        XCTAssertTrue(rows.first { $0.id == secondID }?.message.contains("Second recovery failed") ?? false)

        let currentGeneration = await service.recoveryRevision
        var current = baseline
        current.entries[firstKey]?.appendDiagnostic("First recovery failed")
        current.entries[secondKey]?.appendDiagnostic("Second recovery failed")
        // An older full receipt, a recovery-only receipt, and a provisional full receipt cannot acknowledge A.
        await service.acknowledgeRecoveryDiagnosticSaves(.init(revision: 1,
            recovery: [recoveryFile: .init(store: baseline, generation: olderGeneration)], includedFiles: [recoveryFile, journalFile]))
        await service.acknowledgeRecoveryDiagnosticSaves(.init(revision: 2,
            recovery: [recoveryFile: .init(store: current, generation: currentGeneration)], includedFiles: [recoveryFile]))
        await service.applyPersistenceReceipt(.init(revision: 3,
            recovery: [recoveryFile: .init(store: current, generation: currentGeneration + 1)], includedFiles: [recoveryFile, journalFile]), accepted: false)
        let afterUncovered = await service.recoveryStatuses()
        XCTAssertEqual(afterUncovered.map(\.message), rows.map(\.message))

        await service.resume()
        let publication = Task { try await service.ensurePublication() }
        defer { publication.cancel() }
        let failure = try await recoveryFailure(publication)
        XCTAssertTrue(failure.message.contains("Second recovery failed"))
        XCTAssertFalse(failure.message.contains("First recovery failed"))
        XCTAssertFalse(failure.message.contains(saveError))
        var publicationEvents = await service.publicationUpdates().makeAsyncIterator()
        let emitted = await publicationEvents.next()
        XCTAssertEqual(emitted?.unresolvedFailure, failure)
        let cleanupStartedEarly = await reconciliation.entered
        XCTAssertFalse(cleanupStartedEarly)

        // A snapshot covering B cannot acknowledge A, which is still live in the newer store.
        current.entries[firstKey] = nil
        await service.acknowledgeRecoveryDiagnosticSaves(.init(revision: 4,
            recovery: [recoveryFile: .init(store: current, generation: currentGeneration)], includedFiles: [recoveryFile, journalFile]))
        rows = await service.recoveryStatuses()
        XCTAssertTrue(rows.first { $0.id == firstID }?.message.contains(saveError) ?? false)
        XCTAssertTrue(rows.first { $0.id == firstID }?.message.contains("First recovery failed") ?? false)
        XCTAssertFalse(rows.first { $0.id == secondID }?.message.contains(saveError) ?? true)
        XCTAssertTrue(rows.first { $0.id == secondID }?.message.contains("Second recovery failed") ?? false)
        let liveRevision = await service.recoveryRevision
        XCTAssertEqual(liveRevision, currentGeneration)
        var afterAcknowledgment = await service.publicationUpdates().makeAsyncIterator()
        let retainedFailure = await afterAcknowledgment.next()
        XCTAssertEqual(retainedFailure?.unresolvedFailure, failure)
        let stillBlocked = Task { try await service.ensurePublication() }
        defer { stillBlocked.cancel() }
        let stillBlockedFailure = try await recoveryFailure(stillBlocked)
        XCTAssertEqual(stillBlockedFailure.message, failure.message)

        await service.appendRecoveryFailure(journal: second, configuration: f.configuration,
            error: ShaderRequestError.unavailable("Save current recovery diagnostics"))
        try await waitFor { await reconciliation.entered }
        let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertTrue(saved.entries[firstKey]?.message.contains("First recovery failed") ?? false)
        XCTAssertFalse(saved.entries[firstKey]?.message.contains(saveError) ?? true)
        let log = try String(contentsOf: first.appendingPathComponent("recovery-diagnostic.log"), encoding: .utf8)
        XCTAssertTrue(log.contains(saveError))
        rows = await service.recoveryStatuses()
        XCTAssertFalse(rows.contains { $0.message.contains(saveError) })
        await reconciliation.release()
        try await waitFor { !(await service.hasPendingCleanup()) }
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(first.appendingPathComponent("cleanup-started")))
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(second.appendingPathComponent("cleanup-started")))
    }

    func testRestoredRecoveryEntryWaitsForFullSaveAfterRemovalRollsBack() async throws {
        for (failFullWrite, acknowledgeBeforeFailure) in [(false, false), (true, false), (true, true)] {
            let (root, script) = try recoveryFixture(), job = root.appendingPathComponent("setup")
            let key = RequestPaths.canonical(job), configuration = ShaderRequestConfiguration(repository: root.path)
            let recoveryFile = root.appendingPathComponent("recovery.json"), journalFile = root.appendingPathComponent("journal.json")
            let entry = RequestRecoveryStore.Entry(journal: key, configuration: configuration, disposition: .retainResult, message: "Original checkout problem")
            var baseline = RequestRecoveryStore()
            baseline.entries[key] = entry
            try JSONEncoder().encode(baseline).write(to: recoveryFile)

            let unavailable = RequestPersistence.MetadataAdmission.Unavailable()
            let diagnosticWrite = HeldRecoveryWriter(failureOnRelease: unavailable)
            let removalWrite = HeldRecoveryWriter(empty: true, failureOnRelease: unavailable)
            let journalWrite = DraftReplacementGate(failAfterRelease: failFullWrite, failureOnRelease: unavailable)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, recoveryWriter: { bytes, file in
                    let snapshot = try JSONDecoder().decode(RequestRecoveryStore.self, from: bytes)
                    if snapshot.entries.isEmpty { try removalWrite.write(bytes, file) }
                    else { try diagnosticWrite.write(bytes, file) }
                }, beforePersistenceReplacement: { try journalWrite.before($0) },
                beforeStartupFinalization: { throw unavailable })
            addTeardownBlock { diagnosticWrite.release(); removalWrite.release(); journalWrite.release(); await service.suspend() }
            await service.suspend()
            try await service.initialize(configuration: configuration)

            diagnosticWrite.arm()
            let save = Task { await service.appendRecoveryFailure(journal: job, configuration: configuration,
                error: ShaderRequestError.unavailable("New checkout diagnostic")) }
            defer { save.cancel(); diagnosticWrite.release() }
            try await waitFor { diagnosticWrite.entered }
            diagnosticWrite.release()
            await save.value
            let savedBeforeRollback = await service.recoveryRevision
            baseline.entries[key]?.appendDiagnostic("New checkout diagnostic")

            removalWrite.arm()
            journalWrite.arm(journalFile)
            let removal = Task { try await service.persistRemovingRecoveryEntries([entry]) }
            defer { removal.cancel(); removalWrite.release(); journalWrite.release() }
            try await waitFor { removalWrite.entered }
            let removed = await service.recoveryStatuses()
            XCTAssertFalse(removed.contains { $0.id == entry.id })
            let absentGeneration = await service.recoveryRevision
            let absent = RequestPersistence.CommitReceipt(revision: 1,
                recovery: [recoveryFile: .init(store: RequestRecoveryStore(), generation: absentGeneration)], includedFiles: [recoveryFile, journalFile])
            // An accepted snapshot can omit the row while the removal itself is provisional.
            await service.acknowledgeRecoveryDiagnosticSaves(absent)
            removalWrite.release()
            try await waitFor { journalWrite.entered }

            let evidence = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertEqual(evidence.entries[key]?.id, entry.id)
            XCTAssertTrue(evidence.entries[key]?.message.contains("New checkout diagnostic") ?? false)
            await service.acknowledgeRecoveryDiagnosticSaves(absent)
            await service.acknowledgeRecoveryDiagnosticSaves(.init(revision: 2,
                recovery: [recoveryFile: .init(store: baseline, generation: savedBeforeRollback)], includedFiles: [recoveryFile, journalFile]))
            let originalWarning = "Recovery state could not be saved: "
            let fullSaveWarning = "Request metadata could not be saved: " + unavailable.localizedDescription
            let beforeFullSave = await service.recoveryStatuses().first { $0.id == entry.id }
            XCTAssertTrue(beforeFullSave?.message.contains(originalWarning) ?? false)
            if acknowledgeBeforeFailure {
                let restoredGeneration = await service.recoveryRevision
                await service.acknowledgeRecoveryDiagnosticSaves(.init(revision: 3,
                    recovery: [recoveryFile: .init(store: evidence, generation: restoredGeneration)], includedFiles: [recoveryFile, journalFile]))
                let acknowledged = await service.recoveryStatuses().first { $0.id == entry.id }
                XCTAssertEqual(acknowledged?.message, evidence.entries[key]?.message)
            }
            journalWrite.release()
            do { try await removal.value; XCTFail("Failed removal returned success") }
            catch is RequestPersistence.MetadataAdmission.Unavailable {}
            let afterFullSave = await service.recoveryStatuses().first { $0.id == entry.id }
            XCTAssertTrue(afterFullSave?.message.contains("New checkout diagnostic") ?? false)
            XCTAssertFalse(afterFullSave?.message.contains(originalWarning) ?? true)
            XCTAssertEqual(afterFullSave?.message.contains(fullSaveWarning), failFullWrite && !acknowledgeBeforeFailure)
            XCTAssertEqual(RequestProcessIdentity.evidenceExists(journalFile), !failFullWrite)

            if failFullWrite && !acknowledgeBeforeFailure {
                let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
                XCTAssertEqual(saved.entries[key]?.message, evidence.entries[key]?.message)
                await service.appendRecoveryFailure(journal: job, configuration: configuration,
                    error: ShaderRequestError.unavailable("Later checkout diagnostic"))
                let later = await service.recoveryStatuses().first { $0.id == entry.id }
                let latest = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
                XCTAssertTrue(later?.message.contains("Later checkout diagnostic") ?? false)
                XCTAssertFalse(later?.message.contains(fullSaveWarning) ?? true)
                XCTAssertEqual(later?.message, latest.entries[key]?.message)
                XCTAssertTrue(RequestProcessIdentity.evidenceExists(journalFile))
            }
        }
    }

    func testPostReplacementRollbackRestoresEntryWithOutstandingDiagnosticSave() async throws {
        let (root, script) = try recoveryFixture(), job = root.appendingPathComponent("setup")
        let key = RequestPaths.canonical(job), configuration = ShaderRequestConfiguration(repository: root.path)
        let recoveryFile = root.appendingPathComponent("recovery.json"), journalFile = root.appendingPathComponent("journal.json")
        let faultFile = root.appendingPathComponent("storage-recovery.json")
        let entry = RequestRecoveryStore.Entry(journal: key, configuration: configuration, disposition: .retainResult,
            message: "Original checkout diagnosis")
        var baseline = RequestRecoveryStore()
        baseline.entries[key] = entry
        try JSONEncoder().encode(baseline).write(to: recoveryFile)

        let diagnosticWrite = HeldRecoveryWriter(failureOnRelease: RequestPersistence.MetadataAdmission.Unavailable())
        let removalWrite = HeldRecoveryWriter(empty: true, failAfterReplacement: true)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: script, recoveryWriter: { bytes, file in
                let snapshot = try JSONDecoder().decode(RequestRecoveryStore.self, from: bytes)
                if snapshot.entries.isEmpty { try removalWrite.write(bytes, file) }
                else { try diagnosticWrite.write(bytes, file) }
            })
        addTeardownBlock { diagnosticWrite.release(); removalWrite.release(); await service.suspend() }
        await service.suspend()
        try await service.initialize(configuration: configuration)

        let newDiagnosis = "Outstanding checkout diagnostic"
        let saveWarning = "Recovery state could not be saved: "
        diagnosticWrite.arm()
        let save = Task { await service.appendRecoveryFailure(journal: job, configuration: configuration,
            error: ShaderRequestError.unavailable(newDiagnosis)) }
        defer { save.cancel(); diagnosticWrite.release() }
        try await waitFor { diagnosticWrite.entered }
        diagnosticWrite.release()
        await save.value
        let previousGeneration = await service.recoveryRevision
        baseline.entries[key]?.appendDiagnostic(newDiagnosis)
        let stale = RequestPersistence.CommitReceipt(revision: 1,
            recovery: [recoveryFile: .init(store: baseline, generation: previousGeneration)], includedFiles: [recoveryFile, journalFile])

        removalWrite.arm()
        let removal = Task { try await service.persistRemovingRecoveryEntries([entry]) }
        defer { removal.cancel(); removalWrite.release() }
        try await waitFor { removalWrite.entered }
        let replaced = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertNil(replaced.entries[key])
        removalWrite.release()
        do { try await removal.value; XCTFail("Post-replacement removal should fail") }
        catch is RequestPersistence.Fault {}

        let restored = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertEqual(restored.entries[key]?.id, entry.id)
        XCTAssertEqual(restored.entries[key]?.disposition, entry.disposition)
        XCTAssertEqual(restored.entries[key]?.message, baseline.entries[key]?.message)
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(faultFile))
        await service.acknowledgeRecoveryDiagnosticSaves(stale)
        let rows = await service.recoveryStatuses()
        let restoredRow = rows.first { $0.id == entry.id }
        XCTAssertTrue(restoredRow?.message.contains(newDiagnosis) ?? false)
        XCTAssertTrue(restoredRow?.message.contains(saveWarning) ?? false)
        XCTAssertTrue(rows.contains { $0.kind == .persistence && $0.message.contains("Storage recovery required") })

        try await service.retryReconciliation(replayTrusted: false)
        let settledRows = await service.recoveryStatuses()
        let settled = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertTrue(settledRows.isEmpty)
        XCTAssertNil(settled.entries[key])
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(faultFile))
    }

    func testFailedRequestJournalSaveIsTemporaryAndRetryClearsIt() async throws {
        let (root, script) = try recoveryFixture(), job = root.appendingPathComponent("setup")
        let configuration = ShaderRequestConfiguration(repository: root.path)
        let recoveryFile = root.appendingPathComponent("recovery.json"), journalFile = root.appendingPathComponent("journal.json")
        let key = RequestPaths.canonical(job)
        let gate = DraftReplacementGate(failureOnRelease: RequestPersistence.MetadataAdmission.Unavailable())
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: script,
            beforePersistenceReplacement: { try gate.before($0) },
            beforeStartupFinalization: { throw RequestPersistence.MetadataAdmission.Unavailable() })
        addTeardownBlock { gate.release(); await service.suspend() }
        await service.suspend()
        try await service.initialize(configuration: configuration)
        gate.arm(journalFile)
        let save = Task { await service.appendRecoveryFailure(journal: job, configuration: configuration,
            error: ShaderRequestError.unavailable("Checkout diagnosis")) }
        defer { save.cancel(); gate.release() }
        try await waitFor { gate.entered }
        let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertEqual(saved.entries[key]?.message, "Checkout diagnosis")
        gate.release()
        await save.value
        let row = await service.recoveryStatuses().first
        XCTAssertTrue(row?.message.contains("Request metadata could not be saved: ") ?? false)
        XCTAssertFalse(row?.message.contains("Recovery state could not be saved: ") ?? true)
        let log = try String(contentsOf: job.appendingPathComponent("recovery-diagnostic.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("Request metadata could not be saved: "))

        try await service.retryReconciliation(replayTrusted: false)
        let remaining = await service.recoveryStatuses()
        XCTAssertTrue(remaining.isEmpty)
        let recovered = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertNil(recovered.entries[key])
    }

    func testDetachRetainsItsArchiveIntentsWhenRemovalWriteFails() async throws {
        for (selectDetachedCheckout, failAfterReplacement, repeatingDetach) in [
            (true, false, false), (true, true, false), (true, true, true),
            (false, false, false), (false, true, false), (false, true, true),
        ] {
            let (root, script) = try recoveryFixture()
            let configuration = ShaderRequestConfiguration(repository: root.path)
            let selectedRepository = selectDetachedCheckout ? root : root.appendingPathComponent("selected-checkout")
            let selectedConfiguration = ShaderRequestConfiguration(repository: selectedRepository.path, enabled: true)
            var store = RequestRecoveryStore()
            for (name, mode) in [("setup", "preflight"), ("publication", "publication")] {
                let journal = root.appendingPathComponent(name), key = RequestPaths.canonical(journal)
                _ = try RequestWorkerOperation.begin(mode: mode, configuration: configuration, in: journal)
                store.entries[key] = .init(journal: key, configuration: configuration, disposition: .retainResult, message: "Retain \(name)")
                if repeatingDetach {
                    store.entries[key]?.disposition = .detach
                    store.entries[key]?.archiveID = UUID()
                    store.entries[key]?.primaryDiagnostic = "Detach is waiting for its final save."
                    store.entries[key]?.appendDiagnostic("Earlier save failed")
                }
            }
            let targets = store.entries, selected = try XCTUnwrap(targets.values.first?.id)
            let unrelatedKey = RequestPaths.canonical(root.appendingPathComponent("other-journal"))
            let unrelated = RequestRecoveryStore.Entry(journal: unrelatedKey,
                configuration: .init(repository: root.appendingPathComponent("other-checkout").path),
                disposition: .retainResult, message: "Independent recovery")
            store.entries[unrelatedKey] = unrelated
            let recoveryFile = root.appendingPathComponent("recovery.json")
            let removalBeforeImage = root.appendingPathComponent("before-removal.json")
            let targetKeys = Set(targets.keys)
            try JSONEncoder().encode(store).write(to: recoveryFile)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, recoveryWriter: { bytes, file in
                    let proposed = try JSONDecoder().decode(RequestRecoveryStore.self, from: bytes)
                    if targetKeys.isDisjoint(with: proposed.entries.keys), !RequestProcessIdentity.evidenceExists(removalBeforeImage) {
                        try Data(contentsOf: file).write(to: removalBeforeImage)
                        if failAfterReplacement { try RequestJournalWriter.write(bytes, to: file) }
                        throw POSIXError(.ENOSPC)
                    }
                    try RequestJournalWriter.write(bytes, to: file)
                })
            addTeardownBlock { await service.suspend() }
            await service.suspend()
            try await service.initialize(configuration: selectedConfiguration)

            do { try await service.detachCheckout(.recovery(selected)); XCTFail("Detach accepted a failed removal write") }
            catch { XCTAssertTrue(error.localizedDescription.contains("Storage recovery required")) }

            let live = await service.recoveryStatuses()
            let detaches = live.filter { $0.disposition == .detach }
            XCTAssertEqual(Set(detaches.map(\.id)), Set(targets.values.map(\.id)))
            for entry in detaches {
                XCTAssertTrue(entry.message.hasPrefix("Detach is waiting for its final save."))
                XCTAssertTrue(entry.message.contains("Storage recovery required"))
            }
            let independent = try XCTUnwrap(live.first { $0.id == unrelated.id })
            XCTAssertEqual(independent.disposition, .retainResult)
            XCTAssertTrue(independent.message.contains("Independent recovery"))
            XCTAssertFalse(independent.message.contains("Storage recovery required"))
            let beforeRemoval = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: removalBeforeImage))
            let restored = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertEqual(restored.entries[unrelatedKey]?.id, unrelated.id)
            var expectedArchives: [URL: String] = [:]
            for (key, original) in targets {
                let archive = try XCTUnwrap(beforeRemoval.entries[key]?.archiveID)
                XCTAssertEqual(restored.entries[key]?.id, original.id)
                XCTAssertEqual(restored.entries[key]?.archiveID, archive)
                XCTAssertEqual(restored.entries[key]?.disposition, .detach)
                XCTAssertEqual(restored.entries[key]?.primaryDiagnostic, "Detach is waiting for its final save.")
                XCTAssertTrue(restored.entries[key]?.message.contains("Storage recovery required") == true)
                if repeatingDetach {
                    let diagnostics = try XCTUnwrap(restored.entries[key]?.secondaryDiagnostics)
                    XCTAssertTrue(diagnostics.contains("Earlier save failed"))
                    XCTAssertFalse(diagnostics.contains("Detach is waiting for its final save."))
                    XCTAssertFalse(diagnostics.contains("Detachment is pending until worker processes are confirmed stopped."))
                    XCTAssertEqual(archive, original.archiveID)
                }
                expectedArchives[URL(fileURLWithPath: key)] = "detached-" + archive.uuidString
            }

            try await service.retryReconciliation(replayTrusted: false)
            let remaining = await service.recoveryStatuses()
            XCTAssertTrue(remaining.isEmpty)
            let selectedAfterRetry = await service.configurationValue()
            XCTAssertEqual(selectedAfterRetry.repository, selectedConfiguration.repository)
            let status = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
            XCTAssertFalse(status.enabled)
            XCTAssertEqual(status.message, "Requests disabled. Select a checkout and verify setup before enabling requests again.")
            for (journal, archive) in expectedArchives {
                let archives = try FileManager.default.contentsOfDirectory(atPath: journal.path).filter { $0.hasPrefix("detached-") }
                XCTAssertEqual(archives, [archive])
                let savedOperation = journal.appendingPathComponent(archive).appendingPathComponent(RequestWorkerOperation.filename)
                XCTAssertTrue(RequestProcessIdentity.evidenceExists(savedOperation))
            }
        }
    }

    func testDetachingAnotherCheckoutReportsThatRequestsWereDisabled() async throws {
        let (root, script) = try recoveryFixture()
        let journal = RequestPaths.canonical(root.appendingPathComponent("setup"))
        let entry = RequestRecoveryStore.Entry(journal: journal, configuration: .init(repository: root.appendingPathComponent("old-checkout").path),
            disposition: .retainResult, message: "Old checkout recovery")
        var store = RequestRecoveryStore()
        store.entries[journal] = entry
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = try await recoveryService(root, script: script)
        addTeardownBlock { await service.suspend() }

        try await service.detachCheckout(.recovery(entry.id))

        let configuration = await service.configurationValue()
        XCTAssertEqual(configuration.repository, root.path)
        XCTAssertFalse(configuration.enabled)
        let status = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
        XCTAssertFalse(status.enabled)
        XCTAssertEqual(status.message, "Requests disabled. Select a checkout and verify setup before enabling requests again.")
    }

    func testDetachPublicationFailureClearsAfterAnotherCheckoutRecovers() async throws {
        for replaceFailure in [false, true] {
            let (root, script) = try recoveryFixture()
            let firstJournal = root.appendingPathComponent("a-journal"), secondJournal = root.appendingPathComponent("b-journal")
            let secondCheckout = ShaderRequestConfiguration(repository: root.appendingPathComponent("other-checkout").path)
            let first = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(firstJournal),
                configuration: .init(repository: root.path), disposition: .retainResult, message: "First checkout recovery")
            let second = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(secondJournal),
                configuration: secondCheckout, disposition: .retainResult, message: "Second checkout recovery")
            _ = try RequestWorkerOperation.begin(mode: "preflight", configuration: secondCheckout, in: secondJournal)
            var store = RequestRecoveryStore()
            store.entries = [first.journal: first, second.journal: second]
            let recoveryFile = root.appendingPathComponent("recovery.json")
            try JSONEncoder().encode(store).write(to: recoveryFile)
            let service = try await recoveryService(root, script: script)
            addTeardownBlock { await service.suspend() }
            await service.resume()

            let publication = Task { try await service.ensurePublication(force: true) }
            defer { publication.cancel() }
            let failure = try await recoveryFailure(publication)
            XCTAssertTrue(failure.message.contains("First checkout recovery"))

            try await service.detachCheckout(.recovery(first.id))

            let afterDetach = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertEqual(afterDetach.entries.values.map(\.id), [second.id])
            var pending = await service.publicationUpdates().makeAsyncIterator()
            let blocked = await pending.next()
            XCTAssertEqual(blocked?.unresolvedFailure, failure)

            var newerFailure: ShaderRequestPublicationFailure?
            if replaceFailure {
                let secondPublication = Task { try await service.ensurePublication(force: true) }
                defer { secondPublication.cancel() }
                newerFailure = try await recoveryFailure(secondPublication)
                XCTAssertTrue(newerFailure?.message.contains("Second checkout recovery") == true)
                try await service.retryReconciliation(replayTrusted: false)
            } else {
                let gate = RequestPreparationGate(), authority = UUID()
                await service.registerRevocationCoordinator(id: authority) { await gate.hold() }
                try await service.loadTrustedRevocations([], revision: .init(coordinator: authority, sequence: 0))
                let retry = Task { try await service.retryReconciliation() }
                addTeardownBlock { await gate.release(); retry.cancel() }
                try await waitFor { await gate.entered }
                let checkoutWork = await service.hasActiveCheckoutWork
                XCTAssertFalse(checkoutWork)
                await service.resume()
                var settling = await service.publicationUpdates().makeAsyncIterator()
                let duringRetry = await settling.next()
                XCTAssertEqual(duringRetry?.unresolvedFailure, failure)
                await gate.release()
                try await retry.value
            }

            let afterRecovery = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertTrue(afterRecovery.entries.isEmpty)
            XCTAssertEqual(try RequestWorkerOperation.read(in: secondJournal)?.phase, .complete)
            var completed = await service.publicationUpdates().makeAsyncIterator()
            let event = await completed.next()
            XCTAssertEqual(event?.unresolvedFailure, newerFailure)
            let status = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
            XCTAssertEqual(status.message, "Requests disabled. Select a checkout and verify setup before enabling requests again.")
        }
    }

    func testCommittedDetachWaitsForDepartureHoldOrOwnerlessStorageWrite() async throws {
        for (holdRecovery, writeMetadata) in [(true, false), (true, true), (false, true)] {
            let (root, script) = try recoveryFixture()
            let initial = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Unrelated request", context: try context())
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await initial.cancelQueued(request.id)
            let journal = RequestPaths.canonical(root.appendingPathComponent("setup"))
            let entry = RequestRecoveryStore.Entry(journal: journal,
                configuration: .init(repository: root.appendingPathComponent("old-checkout").path),
                disposition: .retainResult, message: "Old checkout needs recovery")
            var store = RequestRecoveryStore()
            store.entries[journal] = entry
            try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))

            let gate = DraftReplacementGate(failAfterRelease: false)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, beforePersistenceReplacement: { try gate.before($0) })
            let owner = service.retainOwner()
            addTeardownBlock { gate.release(); owner.release(); await service.suspend() }
            await service.suspend()
            try await service.initialize(configuration: .init(repository: root.path, enabled: true))
            await service.resume()
            let publication = Task { try await service.ensurePublication(force: true) }
            defer { publication.cancel() }
            let failure = try await recoveryFailure(publication)
            let authority = TrustedApprovalsCoordinator(read: { nil }, write: { _ in })
            let endpoint = TrustedAuthorityRecoveryEndpoint(authority: authority, ticketID: UUID(), serviceID: service.runtimeID, journal: nil)
            await service.rememberAuthorityRecovery(endpoint)
            try await service.detachCheckout(.recovery(entry.id))

            let hold = holdRecovery ? await service.holdDepartureRecovery() : nil
            if writeMetadata {
                owner.release()
                gate.arm(root.appendingPathComponent("journal.json"))
                let deletion = Task { try await service.deleteFinished(request.id) }
                defer { gate.release(); deletion.cancel() }
                try await waitFor { gate.entered }
                await service.forgetAuthorityRecovery(endpoint)
                await service.resume()
                var stillBlocked = await service.publicationUpdates().makeAsyncIterator()
                let blocked = await stillBlocked.next()
                XCTAssertEqual(blocked?.unresolvedFailure, failure)
                let deferred = await service.schedulingDeferred
                XCTAssertEqual(deferred, !holdRecovery)
                gate.release()
                try await deletion.value
            } else {
                await service.forgetAuthorityRecovery(endpoint)
                await service.resume()
            }
            if let hold {
                var stillBlocked = await service.publicationUpdates().makeAsyncIterator()
                let blocked = await stillBlocked.next()
                XCTAssertEqual(blocked?.unresolvedFailure, failure)
                await service.releaseDepartureRecovery(hold)
            }

            try await waitFor {
                var latest = await service.publicationUpdates().makeAsyncIterator()
                return await latest.next()?.unresolvedFailure == nil
            }
        }
    }

    func testDetachClearsRequestCleanupPublicationFailureAfterFinalSave() async throws {
        for retryRemoval in [false, true] {
            let (root, script) = try recoveryFixture()
            let initial = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Interrupted request", context: try context())
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"), options: .atomic)
            try Data().write(to: root.appendingPathComponent(request.id.uuidString).appendingPathComponent("fail-cleanup"))
            let fault = root.appendingPathComponent("fail-detach-removal")
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, recoveryWriter: { bytes, file in
                    if RequestProcessIdentity.evidenceExists(fault),
                       try JSONDecoder().decode(RequestRecoveryStore.self, from: bytes).entries.isEmpty {
                        try FileManager.default.removeItem(at: fault)
                        throw POSIXError(.ENOSPC)
                    }
                    try RequestJournalWriter.write(bytes, to: file)
                })
            addTeardownBlock { await service.suspend() }
            await service.suspend()
            try await service.initialize(configuration: .init(repository: root.path, enabled: true))
            try await service.revoke("TV")
            await service.resume()
            try await waitFor { await service.recoveryStatuses().contains { $0.kind == .cleanup && $0.message.contains("Fixture cleanup unavailable") && !$0.isRunning } }
            let publication = Task { try await service.ensurePublication(force: true) }
            defer { publication.cancel() }
            let failure = try await recoveryFailure(publication)
            XCTAssertTrue(failure.message.contains("Fixture cleanup unavailable"))

            if retryRemoval {
                try Data().write(to: fault)
                do { try await service.detachCheckout(.request(request.id)); XCTFail("Detach accepted a failed final save") }
                catch { XCTAssertTrue(error.localizedDescription.contains("Storage recovery required")) }
                var pending = await service.publicationUpdates().makeAsyncIterator()
                let beforeRetry = await pending.next()
                XCTAssertEqual(beforeRetry?.unresolvedFailure, failure)
                try await service.retryReconciliation(replayTrusted: false)
            } else { try await service.detachCheckout(.request(request.id)) }

            var completed = await service.publicationUpdates().makeAsyncIterator()
            let event = await completed.next()
            XCTAssertNil(event?.unresolvedFailure)
            let rows = await service.recoveryStatuses()
            XCTAssertTrue(rows.isEmpty)
        }
    }

    func testReconciliationPublicationFailureKeepsEntryIdentityWhenDiagnosticChanges() async throws {
        let (root, script) = try recoveryFixture()
        let firstJournal = root.appendingPathComponent("a-journal"), secondJournal = root.appendingPathComponent("b-journal")
        let first = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(firstJournal),
            configuration: .init(repository: root.path), disposition: .retainResult, message: "Shared diagnostic")
        let second = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(secondJournal),
            configuration: .init(repository: root.appendingPathComponent("other-checkout").path), disposition: .retainResult, message: "Shared diagnostic")
        var store = RequestRecoveryStore()
        store.entries = [first.journal: first, second.journal: second]
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let cancelOnce = root.appendingPathComponent("cancel-detach")
        try Data().write(to: cancelOnce)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: script, reconcileWorker: { journal in
                if RequestPaths.canonical(journal) == first.journal, RequestProcessIdentity.evidenceExists(cancelOnce) {
                    try FileManager.default.removeItem(at: cancelOnce)
                    throw CancellationError()
                }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            })
        addTeardownBlock { await service.suspend() }
        await service.suspend()
        try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        do { try await service.detachCheckout(.recovery(first.id)); XCTFail("Cancelled Detach succeeded") }
        catch is CancellationError {}
        await service.resume()
        let publication = Task { try await service.ensurePublication(force: true) }
        defer { publication.cancel() }
        let failure = try await recoveryFailure(publication)
        XCTAssertTrue(failure.message.contains("Detachment is pending"))

        try await service.detachCheckout(.recovery(second.id))
        var pending = await service.publicationUpdates().makeAsyncIterator()
        let stillBlocked = await pending.next()
        XCTAssertEqual(stillBlocked?.unresolvedFailure, failure)

        try await service.retryReconciliation(replayTrusted: false)
        var completed = await service.publicationUpdates().makeAsyncIterator()
        let event = await completed.next()
        XCTAssertNil(event?.unresolvedFailure)
    }

    func testRetryCompletesDetachAndClearsOnlyItsPublicationFailure() async throws {
        for related in [true, false] {
            let f = try await publicationRecoveryFixture(recoveryWriter: { bytes, file in
                let fault = file.deletingLastPathComponent().appendingPathComponent("fail-detach-removal")
                if RequestProcessIdentity.evidenceExists(fault),
                   try JSONDecoder().decode(RequestRecoveryStore.self, from: bytes).entries.isEmpty {
                    try FileManager.default.removeItem(at: fault)
                    throw POSIXError(.ENOSPC)
                }
                try RequestJournalWriter.write(bytes, to: file)
            })
            addTeardownBlock { await f.service.suspend() }
            let target: ShaderCheckoutDetachTarget
            let failure: ShaderRequestPublicationFailure
            if related {
                _ = try brokenReconciliation(f.root)
                let caller = Task { try await f.service.ensurePublication(force: true) }
                defer { caller.cancel() }
                try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
                await f.service.resume()
                failure = try await recoveryFailure(caller)
                let rows = await f.service.recoveryStatuses()
                target = .recovery(try XCTUnwrap(rows.first { $0.journal?.lastPathComponent == "setup" }).id)
            } else {
                let publication = f.root.appendingPathComponent("publication")
                try FileManager.default.createDirectory(at: publication, withIntermediateDirectories: true)
                try Data().write(to: publication.appendingPathComponent("fail-publication"))
                await f.service.resume()
                do {
                    try await f.service.ensurePublication(force: true)
                    throw ShaderRequestError.unavailable("Expected the fixture's publication failure")
                } catch let reported as ShaderRequestPublicationFailure {
                    XCTAssertFalse(reported.recoveryRequired)
                    XCTAssertTrue(reported.message.contains("Automatic fixture publication failed"))
                    failure = reported
                }
                target = .selectedCheckout
            }

            try Data().write(to: f.root.appendingPathComponent("fail-detach-removal"))
            do { try await f.service.detachCheckout(target); XCTFail("Detach accepted a failed removal write") }
            catch { XCTAssertTrue(error.localizedDescription.contains("Storage recovery required")) }
            var pending = await f.service.publicationUpdates().makeAsyncIterator()
            let beforeRetry = await pending.next()
            XCTAssertEqual(beforeRetry?.unresolvedFailure, failure)

            try await f.service.retryReconciliation(replayTrusted: false)
            var completed = await f.service.publicationUpdates().makeAsyncIterator()
            let afterRetry = await completed.next()
            let status = try await f.service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
            XCTAssertEqual(afterRetry?.unresolvedFailure, related ? nil : failure)
            XCTAssertFalse(status.enabled)
            XCTAssertEqual(status.message, "Requests disabled. Select a checkout and verify setup before enabling requests again.")
        }
    }

    func testCancelledSetupWaiterDoesNotCancelScheduledReconciliation() async throws {
        let gate = RequestPreparationGate(), recorder = JournalVisitRecorder()
        let f = try await publicationRecoveryFixture(reconcile: { journal in
            await recorder.record(journal)
            if journal.lastPathComponent == "setup" { await gate.hold() }
        })
        addTeardownBlock { await gate.release(); await f.service.suspend() }
        let publication = Task { try await f.service.ensurePublication(force: true) }
        defer { Task { await gate.release() }; publication.cancel() }
        await f.service.resume()
        try await waitFor { await gate.entered }
        let configuration = await f.service.configurationValue()
        let verification = Task { try await f.service.verify(configuration: configuration) }
        defer { verification.cancel() }
        try await waitFor { await !f.service.canDisableRequests() }
        verification.cancel()
        await gate.release()

        do { try await verification.value; XCTFail("Cancelled Setup verification succeeded") }
        catch is CancellationError {}
        try await publication.value
        let setup = f.root.appendingPathComponent("setup")
        let visits = await recorder.count(setup)
        XCTAssertEqual(visits, 1)
        XCTAssertNil(try RequestWorkerOperation.read(in: setup))
        let published = await f.service.publicationStatus()
        XCTAssertNotNil(published)
    }

    func testReconciliationAdmissionKeepsMetadataAndCurrentCheckoutDiagnostics() {
        let metadata = "Request metadata write authority changed. Choose Retry Recovery."
        let checkout = "Reserved checkout cleanup must settle."
        XCTAssertEqual(ShaderRequestService.reconciliationAdmissionFailure(metadata, checkoutFailure: nil), metadata)
        XCTAssertEqual(ShaderRequestService.reconciliationAdmissionFailure(metadata, checkoutFailure: metadata), metadata)
        let combined = ShaderRequestService.reconciliationAdmissionFailure(metadata, checkoutFailure: checkout)
        XCTAssertTrue(combined.hasPrefix(metadata))
        XCTAssertTrue(combined.hasSuffix(checkout))
    }

    func testOldReconciliationFailureCannotPoisonNewSuccessfulAttempt() async throws {
        let (root, script) = try recoveryFixture(), gate = ReconciliationRetryGate()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, reconcileWorker: { try await gate.reconcile($0) })
        try await service.initialize(configuration: .init(repository: root.path))
        let old = Task { try await service.retryReconciliation() }
        try await waitFor { await gate.entered }
        do { try await service.retryReconciliation(); XCTFail("Overlapping recovery acquired the lease") } catch {}
        await gate.release()
        do { try await old.value; XCTFail("Old attempt unexpectedly succeeded") } catch {}
        try await service.retryReconciliation()
        let statuses = await service.recoveryStatuses()
        XCTAssertTrue(statuses.isEmpty)
    }

    func testDetachIsDurableDespiteInvalidTerminalWorkerIdentity() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Recovery", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await initial.cancelQueued(request.id)
        let job = root.appendingPathComponent(request.id.uuidString), marker = job.appendingPathComponent("process.json")
        try JSONSerialization.data(withJSONObject: ["pid": 99999, "script": script.path, "directory": root.appendingPathComponent("wrong").path]).write(to: marker)
        let service = try await recoveryService(root, script: script)
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation } }
        try await service.detachCheckout(.request(request.id))
        let restarted = try await recoveryService(root, script: script)
        let configuration = await restarted.configurationValue(), statuses = await restarted.allJobs()
        XCTAssertFalse(configuration.enabled)
        XCTAssertEqual(statuses.first?.stage, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let evidence = try FileManager.default.contentsOfDirectory(atPath: job.path)
        XCTAssertTrue(evidence.contains { $0.hasPrefix("detached-") })
        try await restarted.deleteFinished(request.id)
        let acknowledgements = try JSONDecoder().decode([DetachedCheckoutAcknowledgement].self, from: Data(contentsOf: root.appendingPathComponent("detached-checkouts.json")))
        XCTAssertTrue(acknowledgements.contains { $0.requestID == request.id })
    }

    func testCadenceToleranceAtNominalAndFractionalRates() {
        for (rate, expected) in [(24.0,24.0),(25,25),(50,25),(59.94,29.97),(60,30),(60.0003,30),(120,30),(120.0003,30),(59.9997,29.99985)] {
            XCTAssertEqual(ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: rate), expected, accuracy: 0.000001)
        }
        for (target, nominal) in [(24.0,24.0),(25,25),(24,48),(25,50),(30,60),(24,120),(30,120)] {
            for offset in [-0.01, -0.0003, 0.0003, 0.01] {
                let actual = ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: nominal + offset, preferred: target)
                XCTAssertEqual(actual, min(target, (nominal + offset) / (nominal / target)), accuracy: 0.000001)
            }
        }
        XCTAssertEqual(ShaderPerformanceMonitor.attainableTarget(displayFramesPerSecond: 60.02), 30, accuracy: 0.000001)
        var monitor = ShaderPerformanceMonitor()
        monitor.setTargetFramesPerSecond(25, at: 100)
        XCTAssertNil(monitor.observe(at: 101, deliveredFrames: 0))
        monitor.setTargetFramesPerSecond(24, at: 101)
        XCTAssertNil(monitor.observe(at: 102, deliveredFrames: 0))
        XCTAssertEqual(monitor.targetFramesPerSecond, 24)
    }

    private func publicationRecoveryFixture(gate: RequestPreparationGate? = nil,
        reconcile: @escaping @Sendable (URL) async throws -> Void = { try RequestWorkerProcess.reconcileOrphan(in: $0) },
        recoveryWriter: @escaping @Sendable (Data, URL) throws -> Void = { try RequestJournalWriter.write($0, to: $1) },
        beforeRecoveryDiagnosticLog: (@Sendable (String) async -> Void)? = nil,
        afterRecoveryDiagnosticSave: (@Sendable () async -> Void)? = nil
    ) async throws -> (root: URL, script: URL, authoring: URL, catalog: DirectoryCatalog, service: ShaderRequestService) {
        let (root, script) = try recoveryFixture()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        _ = try initializeRecoveryGit(authoring)
        var source = try String(contentsOf: script, encoding: .utf8)
        source = source.replacingOccurrences(of: "if mode=='preflight':", with: """
        with (job.parent/'operations').open('a') as log: log.write(mode+':'+job.name+'\\n')
        if mode=='publication':
            count=job/'publication-count'
            count.write_text(str(int(count.read_text())+1 if count.exists() else 1))
            if (job/'fail-publication').exists(): emit('failure',message='Automatic fixture publication failed'); raise SystemExit(1)
            emit('preparePublication',requiredPreviewShaderIDs=[])
            reply=json.loads(sys.stdin.readline())
            assert reply['ok'],reply
            emit('publicationReady'); raise SystemExit(0)
        if mode=='preflight':
        """)
        source = source.replacingOccurrences(of: "emit('discarded'); raise SystemExit(0)", with: """
        marker=Path(json.loads(Path(sys.argv[2]).read_text())['repository'])/'.git/holodeck-request-owner.json'
            if marker.exists() and json.loads(marker.read_text())['id']==job.name: marker.unlink()
            emit('discarded'); raise SystemExit(0)
        """)
        try source.write(to: script, atomically: true, encoding: .utf8)
        let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in
            if let gate { await gate.hold() }
            return try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]])
        }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script, reconcileWorker: reconcile,
            recoveryWriter: recoveryWriter, beforeRecoveryDiagnosticLog: beforeRecoveryDiagnosticLog,
            afterRecoveryDiagnosticSave: afterRecoveryDiagnosticSave)
        await service.suspend()
        try await service.initialize(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        return (root, script, authoring, catalog, service)
    }
    private func brokenReconciliation(_ root: URL) throws -> URL {
        let setup = root.appendingPathComponent("setup")
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        let marker = setup.appendingPathComponent("process.json")
        try Data("{}".utf8).write(to: marker)
        let preferences = root.appendingPathComponent("preferences.json")
        if FileManager.default.fileExists(atPath: preferences.path) {
            try Data(contentsOf: preferences).write(to: setup.appendingPathComponent("configuration.json"))
        } else {
            try JSONEncoder().encode(ShaderRequestConfiguration(repository: root.appendingPathComponent("authoring").path))
                .write(to: setup.appendingPathComponent("configuration.json"))
        }
        return marker
    }
    private func recoveryFailure(_ task: Task<Void, Error>) async throws -> ShaderRequestPublicationFailure {
        let backstop = Task { try await Task.sleep(for: .seconds(8)); task.cancel() }
        defer { backstop.cancel() }
        do { try await task.value; XCTFail("Blocked publication succeeded") }
        catch let failure as ShaderRequestPublicationFailure {
            XCTAssertTrue(failure.recoveryRequired)
            XCTAssertTrue(failure.message.contains("recovery"))
            return failure
        }
        throw ShaderRequestError.unavailable("Expected typed recovery failure")
    }

    func testRecoveryFailureSettlesCoalescedWaitersAndAutomaticallyForcesPublicationBeforeJobs() async throws {
        for _ in 0..<3 {
            let f = try await publicationRecoveryFixture(), service = f.service
            let original = try await f.catalog.reload(from: f.authoring)
            try Data("UPDATED\n".utf8).write(to: f.authoring.appendingPathComponent("shaders/plasma/body.metal"))
            let marker = try brokenReconciliation(f.root)
            let queued = ShaderRequest(prompt: "After recovery", context: try context())
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: queued), deviceID: "TV")
            let cache = Task { try await service.ensurePublication() }, forced = Task { try await service.ensurePublication(force: true) }
            try await waitFor { await service.pendingPublicationWaiterCount == 2 }
            await service.resume()
            let first = try await recoveryFailure(cache), second = try await recoveryFailure(forced)
            XCTAssertEqual(first, second)
            let failed = await service.publicationOperationStatus(), pending = await service.pendingPublicationWaiterCount
            XCTAssertEqual(failed.phase, .failed); XCTAssertEqual(failed.failure, first); XCTAssertEqual(pending, 0)
            let head = try JSONDecoder().decode(CatalogHead.self, from: await f.catalog.get(.head, limit: CatalogLimits.headBytes))
            XCTAssertEqual(head.revision, original.catalog.publicationRevision)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("operations").path))
            // An old caller's cancellation cannot cancel the service-owned retry intent.
            cache.cancel(); forced.cancel()
            try FileManager.default.removeItem(at: marker)
            await service.activateScheduling()
            try await service.retryReconciliation()
            try await waitFor { FileManager.default.fileExists(atPath: f.root.appendingPathComponent(queued.id.uuidString).appendingPathComponent("worker-started").path) }
            let publication = await service.publicationStatus()
            XCTAssertNotEqual(publication?.revision, original.catalog.publicationRevision)
            let operations = try String(contentsOf: f.root.appendingPathComponent("operations"), encoding: .utf8).split(separator: "\n").map(String.init)
            XCTAssertEqual(operations, ["publication:publication", "run:" + queued.id.uuidString])
            try await service.detachCheckout(.request(queued.id))
        }
    }

    func testOwnerAndRemainingFailedCleanupRejectPublicationThenRetryAutomatically() async throws {
        let f = try await publicationRecoveryFixture(), a = ShaderRequest(prompt: "Cleanup A", context: try context()), b = ShaderRequest(prompt: "Cleanup B", context: try context())
        for request in [a,b] { _ = try await f.service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: request.id.uuidString) }
        let journal = f.root.appendingPathComponent("journal.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        for i in rows.indices {
            var status = rows[i]["status"] as! [String: Any]; status["stage"] = "failed"
            rows[i]["status"] = status; rows[i]["cleanupPending"] = true
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: journal)
        let aJob = f.root.appendingPathComponent(a.id.uuidString), owner = f.authoring.appendingPathComponent(".git/holodeck-request-owner.json")
        try Data().write(to: aJob.appendingPathComponent("fail-cleanup"))
        try Data().write(to: aJob.appendingPathComponent("hold-cleanup"))
        func setOwner(_ request: ShaderRequest) throws {
            try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": f.root.appendingPathComponent(request.id.uuidString).path]).write(to: owner)
        }
        try setOwner(a)
        let service = ShaderRequestService(catalog: f.catalog, directory: f.root, workerScript: f.script)
        await service.suspend(); try await service.initialize(configuration: .init(repository: f.authoring.path, enabled: true))
        let first = Task { try await service.ensurePublication(force: true) }
        try await waitFor { await service.pendingPublicationWaiterCount == 1 }; await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath: aJob.appendingPathComponent("cleanup-started").path) }
        let waiting = await service.pendingPublicationWaiterCount
        XCTAssertEqual(waiting, 1, "Active cleanup is contention, not a terminal publication failure")
        try FileManager.default.removeItem(at: aJob.appendingPathComponent("hold-cleanup"))
        _ = try await recoveryFailure(first)
        // A newly reconciled owner B cleans successfully; the remaining A failure must also settle callers.
        await service.suspend(); try setOwner(b)
        let second = Task { try await service.ensurePublication() }
        try await waitFor { await service.pendingPublicationWaiterCount == 1 }
        try await service.retryReconciliation(); await service.resume()
        _ = try await recoveryFailure(second)
        let jobs = await service.allJobs()
        XCTAssertTrue(jobs.allSatisfy { $0.stage == .failed })
        let recoveries = await service.recoveryStatuses()
        XCTAssertEqual(recoveries.map(\.id), [a.id])
        try FileManager.default.removeItem(at: aJob.appendingPathComponent("fail-cleanup")); try setOwner(a)
        try await service.retryCleanup(a.id, repository: f.authoring.path, python: "/usr/bin/python3", git: "/usr/bin/git")
        try await waitFor { await service.publicationOperationStatus().revision != nil }
        let cleanup = await service.hasPendingCleanup()
        XCTAssertFalse(cleanup)
        XCTAssertEqual(try String(contentsOf: f.root.appendingPathComponent("publication/publication-count"), encoding: .utf8), "1")
    }

    func testAutomaticPublicationSurvivesSleepWithoutWaitersAndIndividualCancellation() async throws {
        let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate)
        let marker = try brokenReconciliation(f.root)
        let request = Task { try await f.service.ensurePublication(force: true) }
        try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }; await f.service.resume()
        _ = try await recoveryFailure(request)
        try FileManager.default.removeItem(at: marker); try await f.service.retryReconciliation()
        try await waitFor { await gate.entered }
        await f.service.suspend()
        let cancelled = Task { try await f.service.ensurePublication() }
        try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }; cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled caller completed") } catch is CancellationError {}
        await f.service.resume(); await gate.release()
        try await waitFor { await f.service.publicationOperationStatus().revision != nil }
        XCTAssertEqual(try String(contentsOf: f.root.appendingPathComponent("publication/publication-count"), encoding: .utf8), "2")
        let pending = await f.service.pendingPublicationWaiterCount
        XCTAssertEqual(pending, 0)
    }

    func testNativeAutomaticPublicationReportsDirtyCheckoutFailure() async throws {
        let f = try await publicationRecoveryFixture()
        for arguments in [["symbolic-ref", "HEAD", "refs/heads/main"], ["add", "--all"]] {
            let git = Process(); git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.currentDirectoryURL = f.authoring; git.arguments = arguments
            try git.run(); git.waitUntilExit(); XCTAssertEqual(git.terminationStatus, 0)
        }
        try commitFixture(f.authoring)
        let directory = f.root.appendingPathComponent("native")
        let marker = try brokenReconciliation(directory)
        let service = ShaderRequestService(catalog: f.catalog, directory: directory)
        try await service.initialize(configuration: .init(repository: f.authoring.path, enabled: true))
        let first = Task { try await service.ensurePublication(force: true) }
        _ = try await recoveryFailure(first)
        try Data("dirty".utf8).write(to: f.authoring.appendingPathComponent("shaders/plasma/body.metal"))
        try FileManager.default.removeItem(at: marker); try await service.retryReconciliation()
        try await waitFor { await service.publicationOperationStatus().failure?.recoveryRequired == false }
        let failure = await service.publicationOperationStatus().failure
        XCTAssertTrue(failure?.message.contains("clean checkout") == true, "Observed \(String(describing: failure))")
    }

    func testAutomaticOperationalFailureIsVisibleAndDoesNotLoopThenExplicitRetrySucceeds() async throws {
        let f = try await publicationRecoveryFixture(), marker = try brokenReconciliation(f.root)
        let publication = f.root.appendingPathComponent("publication")
        try FileManager.default.createDirectory(at: publication, withIntermediateDirectories: true)
        try Data().write(to: publication.appendingPathComponent("fail-publication"))
        let request = Task { try await f.service.ensurePublication(force: true) }
        try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }; await f.service.resume()
        let recovery = try await recoveryFailure(request)
        try FileManager.default.removeItem(at: marker); try await f.service.retryReconciliation()
        try await waitFor { await f.service.publicationOperationStatus().failure?.recoveryRequired == false }
        let failed = await f.service.publicationOperationStatus()
        XCTAssertGreaterThan(failed.sequence, recovery.operationSequence)
        XCTAssertTrue(failed.failure?.message.contains("Automatic fixture publication failed") == true)
        try await f.service.retryReconciliation()
        XCTAssertEqual(try String(contentsOf: publication.appendingPathComponent("publication-count"), encoding: .utf8), "1")
        try FileManager.default.removeItem(at: publication.appendingPathComponent("fail-publication"))
        try await f.service.ensurePublication(force: true)
        let restored = await f.service.publicationStatus()
        XCTAssertNotNil(restored)
    }

    func testDisableDetachAndCheckoutReplacementClearAutomaticPublicationIntent() async throws {
        for mode in ["disable", "detach", "replace"] {
            let f = try await publicationRecoveryFixture(), marker = try brokenReconciliation(f.root)
            let request = Task { try await f.service.ensurePublication(force: true) }
            try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }; await f.service.resume()
            _ = try await recoveryFailure(request)
            if mode == "disable" { try await f.service.disable() }
            if mode == "detach" {
                let target = await f.service.recoveryStatuses().first { $0.kind == .reconciliation }!
                try await f.service.detachCheckout(.recovery(target.id))
            }
            if mode == "replace" {
                let other = try requestAuthoringFixture(f.root.appendingPathComponent("other"))
                try await f.service.initialize(configuration: .init(repository: other.path, enabled: true))
            }
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            try await f.service.retryReconciliation()
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("publication/publication-count").path))
            let state = await f.service.publicationOperationStatus()
            XCTAssertEqual(state.phase, .idle)
        }
    }

    func testStaleReconciliationCannotRejectNewerPreparingPublication() async throws {
        for _ in 0..<3 {
            let reconciliation = ReconciliationRetryGate(), preparation = RequestPreparationGate()
            let f = try await publicationRecoveryFixture(gate: preparation, reconcile: { try await reconciliation.reconcile($0) })
            let old = Task { try await f.service.retryReconciliation() }
            try await waitFor { await reconciliation.entered }
            let request = Task { try await f.service.ensurePublication(force: true) }
            try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
            do { try await f.service.retryReconciliation(); XCTFail("Overlapping recovery acquired the lease") } catch {}
            await reconciliation.release()
            do { try await old.value; XCTFail("Old reconciliation unexpectedly succeeded") } catch {}
            try await f.service.retryReconciliation(); await f.service.resume()
            try await waitFor { await preparation.entered }
            let state = await f.service.publicationOperationStatus()
            XCTAssertEqual(state.phase, .preparing); XCTAssertNil(state.failure)
            await preparation.release(); try await request.value
        }
    }

    func testDetachedCopyCannotConsumeOriginalProofAndAliasConsumesOnlyItsOwnPath() async throws {
        let (root, script) = try recoveryFixture(), original = root.appendingPathComponent("original"), copy = root.appendingPathComponent("copy")
        let gitdir = try initializeRecoveryGit(original), id = UUID(), other = UUID(), identity = UUID().uuidString
        let job = root.appendingPathComponent(id.uuidString), otherJob = root.appendingPathComponent(other.uuidString)
        let marker = gitdir.appendingPathComponent("holodeck-request-owner.json")
        try Data(identity.utf8).write(to: gitdir.appendingPathComponent("holodeck-checkout-id"))
        try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "directory": job.path]).write(to: marker)
        try FileManager.default.copyItem(at: original, to: copy)
        let proofs = [DetachedCheckoutAcknowledgement(requestID: id, directory: job.path, repository: original.path, checkoutID: identity),
                      DetachedCheckoutAcknowledgement(requestID: other, directory: otherJob.path, repository: copy.path, checkoutID: identity)]
        let acknowledgements = root.appendingPathComponent("detached-checkouts.json")
        try JSONEncoder().encode(proofs).write(to: acknowledgements)
        try """
        import json,sys
        from pathlib import Path
        config=json.loads(Path(sys.argv[2]).read_text()); proof=config.get('detachedOwner')
        if not proof:
            print(json.dumps({'event':'failure','message':'Unacknowledged checkout owner'}),flush=True); raise SystemExit(1)
        assert Path(proof['repository']).resolve()==Path(config['repository']).resolve()
        marker=Path(config['repository'])/'.git/holodeck-request-owner.json'; marker.unlink()
        print(json.dumps({'event':'preflight','checkoutID':'\(identity)'}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        try await service.initialize(configuration: .init(repository: original.path))
        do { try await service.verify(configuration: .init(repository: copy.path)); XCTFail("Copied owner was accepted") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.appendingPathComponent(".git/holodeck-request-owner.json").path))
        XCTAssertEqual(try JSONDecoder().decode([DetachedCheckoutAcknowledgement].self, from: Data(contentsOf: acknowledgements)), proofs)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
        try await service.verify(configuration: .init(repository: alias.path))
        let verified = await service.configurationValue()
        XCTAssertEqual(verified.repository, RequestPaths.canonical(original))
        XCTAssertEqual(try JSONDecoder().decode([DetachedCheckoutAcknowledgement].self, from: Data(contentsOf: acknowledgements)), [proofs[1]])
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: copy)
        let restarted = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        try await restarted.initialize(configuration: .init())
        let config = await restarted.configurationValue()
        XCTAssertTrue(config.enabled, "A proof for a different path with the same UUID must not disable this checkout")
        XCTAssertEqual(config.repository, RequestPaths.canonical(original), "Retargeting the selected alias cannot relocate ownership")
    }

    func testPerformanceDedupPerDeviceShaderVersionAndRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let service = try await service(root), context = try context()
        var request = ShaderRequest(purpose: .performance, origin: .automatic, prompt: "Optimize", context: context,
            performance: .init(framesPerSecond: Array(repeating: 20, count: 10), gpuMilliseconds: [], device: "TV", sourceHash: context.sourceHash))
        let first = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        request.id = UUID()
        let same = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-A")
        XCTAssertEqual(first.jobs.first?.id, same.jobs.first?.id)
        let other = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV-B")
        XCTAssertEqual(other.jobs.first?.id, request.id)
        try await service.revoke("TV-A")
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first { $0.deviceID == "TV-A" }?.stage, .cancelled)
        XCTAssertEqual(jobs.first { $0.deviceID == "TV-B" }?.stage, .queued)
    }

    func testFailedCatalogInstallationDoesNotPublishPreferencesProposal() async throws {
        let (root, script) = try recoveryFixture(), old = try requestAuthoringFixture(root.appendingPathComponent("old")), new = try requestAuthoringFixture(root.appendingPathComponent("new"))
        let catalogDirectory = root.appendingPathComponent("catalog"), preferences = root.appendingPathComponent("preferences.json")
        let accepted = ShaderRequestConfiguration(repository: old.path), bytes = try JSONEncoder().encode(accepted)
        try bytes.write(to: preferences)
        let originalCatalog = DirectoryCatalog(directory: catalogDirectory), previous = try await originalCatalog.reload(from: old)
        var files = DirectoryCatalogFileOperations(); files.writeMarker = { _, _ in throw POSIXError(.EIO) }
        let catalog = DirectoryCatalog(directory: catalogDirectory, files: files); _ = try await catalog.cached()
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: accepted)
        do { _ = try await service.reloadRepository(new); XCTFail("Failed publication installed") } catch {}
        XCTAssertEqual(try Data(contentsOf: preferences), bytes)
        let configuration = await service.configurationValue(); XCTAssertEqual(configuration, accepted)
        let store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertTrue(store.entries.isEmpty)
        let head = try JSONDecoder().decode(CatalogHead.self, from: await catalog.get(.head, limit: CatalogLimits.headBytes))
        XCTAssertEqual(head.revision, previous.catalog.publicationRevision)
    }
    func testAcceptedCancellationCannotBeRevivedByOwnershipReconciliation() async throws {
        let (root, script) = try recoveryFixture(), observed = RecoveryGate(), writing = DraftReplacementGate(failAfterRelease: false)
        let request = ShaderRequest(prompt: "Cancel during reconciliation", context: try context())
        let gitdir = try initializeRecoveryGit(root)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            reconcileWorker: { if $0.lastPathComponent == request.id.uuidString { try await observed.wait() } },
            beforePersistenceReplacement: { try writing.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": RequestPaths.canonical(root.appendingPathComponent(request.id.uuidString))]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
        await service.resume(); try await waitFor { await observed.hasEntered }
        writing.arm(root.appendingPathComponent("journal.json")); defer { writing.release() }
        let cancel = Task { try await service.cancelQueued(request.id) }
        try await waitFor { writing.entered }
        await observed.release()
        let suspend = Task { await service.suspend() }
        await Task.yield(); writing.release()
        try await cancel.value; await suspend.value
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first?.stage, .cancelled)
        XCTAssertNil(ShaderRequestScheduling.next(in: jobs))
    }
    func testDeliveryCannotResurrectDeletionPendingRecord() async throws {
        let (root, script) = try recoveryFixture(), deletion = DraftReplacementGate(failAfterRelease: false)
        let request = ShaderRequest(prompt: "Delete with delivery in flight", context: try context())
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            removeRecordDirectory: { url in try deletion.before(url); try FileManager.default.removeItem(at: url) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await service.cancelQueued(request.id)
        deletion.arm(root.appendingPathComponent(request.id.uuidString)); defer { deletion.release() }
        let remove = Task { try await service.deleteFinished(request.id) }
        try await waitFor { deletion.entered }
        let poll = Task { try await service.control(operation: "requestDelivery", payload: .init(requestID: request.id, answer: UUID().uuidString), deviceID: "TV") }
        deletion.release(); try await remove.value
        do { _ = try await poll.value; XCTFail("Deleted record accepted delivery") } catch {}
        let jobs = await service.allJobs(); XCTAssertTrue(jobs.isEmpty)
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [Any]
        XCTAssertEqual(rows?.count, 0)
    }
    func testNoOpDeliveryAndDuplicatesDoNoMetadataWorkWhileAnotherCommitWaits() async throws {
        let (root, script) = try recoveryFixture(), writing = DraftReplacementGate(failAfterRelease: false)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, beforePersistenceReplacement: { try writing.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let first = ShaderRequest(prompt: "Accepted", context: try context()), pending = ShaderRequest(prompt: "Still committing", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV1")
        let input = try context()
        var performance = ShaderRequest(purpose: .performance, origin: .automatic, prompt: "Optimize", context: input,
            performance: .init(framesPerSecond: Array(repeating: 20, count: 10), gpuMilliseconds: [], device: "TV3", sourceHash: input.sourceHash))
        let performanceID = performance.id
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: performance), deviceID: "TV3")
        let before = await service.persistenceStatistics()
        for _ in 0..<10 {
            _ = try await service.control(operation: "requestDelivery", payload: .init(requestID: first.id, answer: UUID().uuidString), deviceID: "TV1")
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV1")
        }
        let after = await service.persistenceStatistics()
        for key in ["metadataEncodings", "reads", "hashes", "journal.json", "recovery.json"] { XCTAssertEqual(before[key], after[key], key) }
        writing.arm(root.appendingPathComponent("journal.json")); defer { writing.release() }
        let submission = Task { try await service.control(operation: "requestSubmit", payload: .init(request: pending), deviceID: "TV2") }
        try await waitFor { writing.entered }
        let response = try await service.control(operation: "requestDelivery", payload: .init(requestID: first.id, answer: UUID().uuidString), deviceID: "TV1")
        XCTAssertEqual(response.jobs.first?.id, first.id)
        performance.id = UUID()
        let dedup = try await service.control(operation: "requestSubmit", payload: .init(request: performance), deviceID: "TV3")
        XCTAssertEqual(dedup.jobs.first?.id, performanceID)
        let jobs = await service.allJobs(); XCTAssertFalse(jobs.contains { $0.id == pending.id })
        writing.release(); _ = try await submission.value
    }
    func testEmptyWorkerFailureDoesNotAppendEmptyOriginalError() async throws {
        let (root, script) = try recoveryFixture(), job = root.appendingPathComponent("job"), worker = RequestWorkerProcess(script: script)
        try "import json,sys; from pathlib import Path; Path(sys.argv[3],'children.json').write_text('{'); print(json.dumps(dict(event='failure',message='')),flush=True); raise SystemExit(1)".write(to: script, atomically: true, encoding: .utf8)
        do { for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: job) {}; XCTFail("Invalid registry succeeded") }
        catch { XCTAssertTrue(error is RequestWorkerEvidenceError); XCTAssertFalse(error.localizedDescription.contains("Original worker error:")) }
        do { try await worker.waitForExit() } catch { XCTAssertTrue(error is RequestWorkerEvidenceError) }
    }
    func testDetachDuringCatalogAcceptanceWaitsAndPreservesAcceptedFolder() async throws {
        let (root, script) = try recoveryFixture(), old = try requestAuthoringFixture(root.appendingPathComponent("old")), new = try requestAuthoringFixture(root.appendingPathComponent("new")), writing = DraftReplacementGate(failAfterRelease: false)
        let folder = root.appendingPathComponent("catalog")
        var files = DirectoryCatalogFileOperations()
        files.writeMarker = { bytes, url in try writing.before(url); try bytes.write(to: url, options: .atomic) }
        let catalog = DirectoryCatalog(directory: folder, files: files)
        _ = try await catalog.reload(from: old)
        let config = ShaderRequestConfiguration(repository: old.path)
        try JSONEncoder().encode(config).write(to: root.appendingPathComponent("preferences.json"))
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: config)
        writing.arm(folder.appendingPathComponent("current.json")); defer { writing.release() }
        let reload = Task { try await service.reloadRepository(new) }
        try await waitFor { writing.entered }
        let detach = Task { try await service.detachCheckout(.selectedCheckout) }
        try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .detach } }
        writing.release()
        _ = try await reload.value; try await detach.value
        let accepted = await service.configurationValue()
        XCTAssertEqual(accepted.repository, RequestPaths.canonical(new)); XCTAssertFalse(accepted.enabled)
        let saved = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: root.appendingPathComponent("preferences.json")))
        XCTAssertEqual(saved, accepted)
    }
    func testCancellationAfterCatalogInstallationFinishesPreferencesAcceptance() async throws {
        let (root, script) = try recoveryFixture(), old = try requestAuthoringFixture(root.appendingPathComponent("old")), new = try requestAuthoringFixture(root.appendingPathComponent("new"))
        let slot = ReloadCancellationSlot()
        var files = DirectoryCatalogFileOperations()
        files.writeMarker = { data, url in try data.write(to: url, options: .atomic); slot.cancel() }
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), files: files)
        _ = try await catalog.reload(from: old)
        let config = ShaderRequestConfiguration(repository: old.path)
        try JSONEncoder().encode(config).write(to: root.appendingPathComponent("preferences.json"))
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: config)
        let task = Task { try await service.reloadRepository(new) }
        slot.install { task.cancel() }
        let selection = try await task.value
        XCTAssertEqual(selection.configuration.repository, RequestPaths.canonical(new))
        let saved = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: root.appendingPathComponent("preferences.json")))
        XCTAssertEqual(saved, selection.configuration)
    }
    func testInstalledPublicationSurvivesRejectedPreferencesProposal() async throws {
        let (root, script) = try recoveryFixture(), old = try requestAuthoringFixture(root.appendingPathComponent("old")), new = try requestAuthoringFixture(root.appendingPathComponent("new")), gate = DraftReplacementGate()
        let body = new.appendingPathComponent("shaders/plasma/body.metal")
        var source = try Data(contentsOf: body); source.append(Data("\n// changed publication\n".utf8)); try source.write(to: body)
        let configuration = ShaderRequestConfiguration(repository: old.path), preferences = root.appendingPathComponent("preferences.json")
        let accepted = try JSONEncoder().encode(configuration); try accepted.write(to: preferences)
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog")); let previous = try await catalog.reload(from: old)
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script, beforePersistenceReplacement: { try gate.before($0) })
        await service.suspend(); try await service.initialize(configuration: configuration)
        gate.arm(preferences); gate.release()
        do { _ = try await service.reloadRepository(new); XCTFail("Rejected settings succeeded") } catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        let head = try JSONDecoder().decode(CatalogHead.self, from: await catalog.get(.head, limit: CatalogLimits.headBytes))
        XCTAssertNotEqual(head.revision, previous.catalog.publicationRevision)
        let publication = await service.publicationStatus(); XCTAssertEqual(publication?.revision, head.revision)
        let selected = await service.configurationValue(); XCTAssertEqual(selected, configuration)
        XCTAssertEqual(try Data(contentsOf: preferences), accepted)
        try await service.retryReconciliation()
        let after = await service.configurationValue(); XCTAssertEqual(after, configuration)
        let confirmed = await service.publicationStatus(); XCTAssertEqual(confirmed?.revision, head.revision)
    }

    func testPostStartupRepositorySelectionDrivesNextForcedPublication() async throws {
        let f = try await publicationRecoveryFixture()
        let previous = try await f.catalog.reload(from: f.authoring)
        try await f.service.disable()
        let selected = try requestAuthoringFixture(f.root.appendingPathComponent("selected"))
        try Data("SELECTED\n".utf8).write(to: selected.appendingPathComponent("shaders/plasma/body.metal"))
        let accepted = try await f.service.reloadRepository(selected)
        XCTAssertEqual(accepted.configuration.repository, RequestPaths.canonical(selected))
        XCTAssertNotEqual(accepted.publication.catalog.publicationRevision, previous.catalog.publicationRevision)
        await f.service.resume(); try await f.service.ensurePublication(force: true)
        let cfg = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: f.root.appendingPathComponent("publication/configuration.json")))
        XCTAssertEqual(cfg.repository, RequestPaths.canonical(selected))
        let status = await f.service.publicationStatus(); XCTAssertEqual(status?.revision, accepted.publication.catalog.publicationRevision)
    }

    func testRejectedAndFailedRepositorySelectionPreservePreviousState() async throws {
        let f = try await publicationRecoveryFixture(), previous = try await f.catalog.reload(from: f.authoring)
        do { _ = try await f.service.selectRepository(f.root); XCTFail("Enabled checkout changed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Disable shader requests")) }
        try await f.service.disable()
        let before = try Data(contentsOf: f.root.appendingPathComponent("preferences.json"))
        do { _ = try await f.service.reloadRepository(f.root.appendingPathComponent("missing")); XCTFail("Invalid folder loaded") } catch {}
        XCTAssertEqual(try Data(contentsOf: f.root.appendingPathComponent("preferences.json")),before)
        let cfg = await f.service.configurationValue(); XCTAssertEqual(cfg.repository,f.authoring.path)
        let head = try JSONDecoder().decode(CatalogHead.self, from: await f.catalog.get(.head, limit: CatalogLimits.headBytes))
        XCTAssertEqual(head.revision,previous.catalog.publicationRevision)
    }

    func testRepositorySelectionOwnsLeaseUntilPublicationCompletes() async throws {
        for _ in 0..<10 {
            let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate)
            try await f.service.disable()
            let selecting = Task { try await f.service.reloadRepository(f.authoring) }
            try await waitFor { await gate.entered }
            do { _ = try await f.service.selectRepository(f.root); XCTFail("Changed repository during preparation") }
            catch { XCTAssertTrue(error.localizedDescription.contains("Wait for active")) }
            do { try await f.service.detachCheckout(.selectedCheckout); XCTFail("Detached during selection") }
            catch { XCTAssertTrue(error.localizedDescription.contains("finish loading")) }
            await gate.release(); _ = try await selecting.value
        }
    }

    func testUnsupportedInterpreterIsRejectedBeforeWorkerParsing() async throws {
        let (root, _) = try recoveryFixture(), interpreter = root.appendingPathComponent("old-python"), script = root.appendingPathComponent("invalid.py")
        try "this worker deliberately cannot parse!".write(to: script, atomically: true, encoding: .utf8)
        try """
        #!/usr/bin/python3
        import sys
        args=sys.argv[1:];index=args.index('-c');source=args[index+1]
        sys.argv=['-c']+args[index+2:];sys.version_info=(3,7,0)
        exec(compile(source,'bootstrap','exec'))
        """.write(to: interpreter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath: interpreter.path)
        var config = ShaderRequestConfiguration(repository: root.path); config.python = interpreter.path
        let worker = RequestWorkerProcess(script: script); var diagnostic: String?
        do { for try await event in worker.run(mode: "run", configuration: config, directory: root.appendingPathComponent("unsupported")) { diagnostic = event.message } }
        catch { XCTAssertTrue(error is ShaderRequestError && (error.localizedDescription.contains("Python 3.9 or later") || error.localizedDescription.contains("exit 2"))) }
        try await worker.waitForExit(); XCTAssertTrue(diagnostic?.contains("Python 3.9 or later") == true)
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("unsupported/worker-stderr.log"), encoding: .utf8).contains("SyntaxError"))
    }

    func testRepeatedStopSignalsEachBirthIdentityOnceAndRetiresIt() async throws {
        let (root, _) = try recoveryFixture(), script = root.appendingPathComponent("stop-once.py"), probe = RequestSignalProbe()
        try """
        import signal,time
        def stop(*args):
            signal.signal(signal.SIGTERM,signal.SIG_IGN)
            time.sleep(.1)
            raise SystemExit(0)
        signal.signal(signal.SIGTERM,stop)
        print('{"event":"ready"}',flush=True)
        time.sleep(60)
        """.write(to: script, atomically: true, encoding: .utf8)
        let worker = RequestWorkerProcess(script: script, groups: .init(signal: { pid, value in _ = probe.signal(pid,value); return kill(pid,value) }))
        do {
            for try await event in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("stop-once")) {
                if event.event == "ready" { worker.stop(); worker.stop(); worker.stop() }
            }
            XCTFail("Cancellation succeeded")
        } catch is CancellationError {}
        try await worker.waitForExit()
        XCTAssertEqual(probe.signalCount,1)
        worker.stop(); worker.stop(); XCTAssertEqual(probe.signalCount,1)
    }

    func testTransientRegistryGapSettlesBeforeSuccessfulWorkerCompletion() async throws {
        for _ in 0..<10 {
            let (root, _) = try recoveryFixture(), script = root.appendingPathComponent("registry-gap.py")
            let bundled = try XCTUnwrap(RequestWorkerProcess.bundledScript)
            try """
            import importlib.util,subprocess,sys,time
            from pathlib import Path
            spec=importlib.util.spec_from_file_location('worker',\(String(reflecting: bundled.path)));w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
            job=Path(sys.argv[3]);gate=job/'go'
            code="import subprocess,sys,time;from pathlib import Path;gate=Path(sys.argv[1]);exec('while not gate.exists(): time.sleep(.005)');subprocess.Popen([sys.executable,'-c','import time;time.sleep(.2)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)"
            parent=subprocess.Popen([sys.executable,'-c',code,str(gate)],start_new_session=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            birth=w.process_identity(parent.pid);w.write(job/'children.json',[{'leader':birth,'members':[birth]}])
            gate.touch();parent.wait()
            deadline=w.process_clock()+5
            while w.group_members(parent.pid):
                assert w.process_clock()<deadline, 'Fixture descendant did not settle'
                time.sleep(.005)
            (job/'children.json').unlink();print('{"event":"done"}',flush=True)
            """.write(to: script, atomically: true, encoding: .utf8)
            let worker = RequestWorkerProcess(script: script)
            var done = false
            for try await event in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("gap")) { done = done || event.event == "done" }
            try await worker.waitForExit(); XCTAssertTrue(done)
        }
    }

    func testPostExitSupervisorIdleCPUAndPollBudget() async throws {
        guard ProcessInfo.processInfo.environment["HOLODECK_PROFILE_WORKER"] == "1" else { throw XCTSkip("Set HOLODECK_PROFILE_WORKER=1 with an optimized build") }
        let (root, _) = try recoveryFixture(), script = root.appendingPathComponent("idle.py"), bundled = try XCTUnwrap(RequestWorkerProcess.bundledScript)
        try """
        import importlib.util,subprocess,sys
        from pathlib import Path
        spec=importlib.util.spec_from_file_location('worker',\(String(reflecting: bundled.path)));w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
        child=subprocess.Popen([sys.executable,'-u','-c',"import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);print('ready',flush=True);time.sleep(60)"],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,start_new_session=True)
        child.stdout.readline();birth=w.process_identity(child.pid)
        w.write(Path(sys.argv[3])/'children.json',[{'leader':birth,'members':[birth]}])
        """.write(to: script, atomically: true, encoding: .utf8)
        let waits = WorkerWaitCounter()
        let worker = RequestWorkerProcess(script: script, groups: .init(wait: { duration in waits.record(); Thread.sleep(forTimeInterval: duration) }))
        let start = Date(), cpu = clock()
        for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("idle")) {}
        try await worker.waitForExit()
        let elapsed = Date().timeIntervalSince(start), used = Double(clock()-cpu)/Double(CLOCKS_PER_SEC)
        XCTAssertLessThan(Double(waits.count)/elapsed,50); XCTAssertLessThan(used/elapsed,0.2)
        print("Supervisor idle: \(Double(waits.count)/elapsed) polls/s, \(used/elapsed*100)% CPU")
    }

    func testTeardownRecoveryPersistsResumeIntentWithoutDiscardingCheckpoint() async throws {
        for _ in 0..<10 {
            let (root, script) = try recoveryFixture(), gate = WorkerExitFailureGate()
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
                workerScript: script, waitForWorker: { try await gate.wait($0) })
            await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
            let request = ShaderRequest(prompt: "Preserve", context: try context()), job = root.appendingPathComponent(request.id.uuidString)
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try Data("preserved".utf8).write(to: job.appendingPathComponent("changes.patch"))
            await service.resume(); try await waitFor { FileManager.default.fileExists(atPath: job.appendingPathComponent("worker-started").path) }
            await service.suspend()
            try await waitFor {
                (try? JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json"))).entries.values.contains { $0.disposition == .resume }) == true
            }
            try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .resume && !$0.isRunning } }
            let store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
            XCTAssertEqual(store.entries.values.first?.requestID, request.id)
            let saved = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])?.first)
            XCTAssertNotEqual(saved["cleanupPending"] as? Bool, true)
            XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("changes.patch"), encoding: .utf8), "preserved")
            let gitdir = try initializeRecoveryGit(root)
            try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": RequestPaths.canonical(job)]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
            let restarted = try await recoveryService(root, script: script)
            try await restarted.retryReconciliation()
            await restarted.resume()
            try await waitFor { (try? String(contentsOf: job.appendingPathComponent("worker-count"), encoding: .utf8)) == "2" }
            let status = await restarted.allJobs().first
            XCTAssertFalse(status?.stage.terminal ?? true); XCTAssertFalse(status?.message.contains("revoked") ?? true)
            await restarted.suspend()
            try await restarted.detachCheckout(.request(request.id))
        }
    }

    func testPublishedResultSurvivesTeardownFailureAndRecovery() async throws {
        let (root, script) = try recoveryFixture(), gate = WorkerExitFailureGate()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        try """
        import json,sys
        print(json.dumps({'event':'preparePublication','requiredPreviewShaderIDs':[]}),flush=True)
        assert json.loads(sys.stdin.readline())['ok']
        print(json.dumps({'event':'result','result':{'outputKind':'edited','shaderID':'plasma','changed':False,'summary':'Published','approximations':[]}}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, waitForWorker: { try await gate.wait($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: true))
        let request = ShaderRequest(prompt: "Published", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume(); try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .retainResult } }
        let before = await service.allJobs().first
        XCTAssertEqual(before?.stage, .awaitingActivation); XCTAssertEqual(before?.result?.summary, "Published")
        try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .retainResult && !$0.isRunning } }
        try await service.retryReconciliation()
        let after = await service.allJobs().first
        XCTAssertEqual(after?.stage, .awaitingActivation); XCTAssertEqual(after?.result?.summary, before?.result?.summary)
    }

    func testPendingDetachSurvivesFailureAndRestartUntilRecoveryCompletes() async throws {
        let (root, script) = try recoveryFixture(), gate = DetachRecoveryFailureGate()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, reconcileWorker: { try await gate.reconcile($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Detach", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        do { try await service.detachCheckout(.request(request.id)); XCTFail("Incomplete teardown detached") } catch is RequestWorkerTeardownError {}
        let store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertEqual(store.entries.values.first?.disposition, .detach)
        do { try await service.deleteFinished(request.id); XCTFail("Deleted pending recovery") } catch {}
        let restarted = try await recoveryService(root, script: script)
        try await restarted.retryReconciliation()
        let status = await restarted.allJobs().first
        XCTAssertEqual(status?.stage, .failed); XCTAssertTrue(status?.message.contains("detached") == true)
        let entries = await restarted.recoveryStatuses(); XCTAssertTrue(entries.isEmpty)
        let config = await restarted.configurationValue(); XCTAssertFalse(config.enabled)
    }

    func testLegacyOwnershipFailureIsRecheckedUntilMigrationActuallySucceeds() async throws {
        let (root, script) = try recoveryFixture(), original = try await recoveryService(root, script: script)
        let gitdir = try initializeRecoveryGit(root), request = ShaderRequest(prompt: "Legacy", context: try context())
        _ = try await original.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await original.detachCheckout(.request(request.id))
        for name in ["detached-checkouts.json", "recovery.json"] { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        let preferences = root.appendingPathComponent("preferences.json")
        var config = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: preferences)); config.enabled = true
        try JSONEncoder().encode(config).write(to: preferences)
        let owner = gitdir.appendingPathComponent("holodeck-request-owner.json"); try Data("{".utf8).write(to: owner)
        let restarted = try await recoveryService(root, script: script)
        for _ in 0..<2 {
            do { try await restarted.retryReconciliation(); XCTFail("Skipped unreadable legacy proof") }
            catch { XCTAssertTrue(error.localizedDescription.contains("ownership marker is unreadable")) }
        }
        var store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertFalse(store.legacyMigrationComplete)
        try FileManager.default.removeItem(at: owner); try await restarted.retryReconciliation()
        store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertTrue(store.legacyMigrationComplete); XCTAssertTrue(store.entries.isEmpty)
        let restored = await restarted.configurationValue(); XCTAssertTrue(restored.enabled)
    }

    func testDamagedConfigurationDoesNotBlockSafeReconciliationAndUnknownTargetIsExplicit() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let journal = root.appendingPathComponent("publication")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: journal.appendingPathComponent("configuration.json"))
        try await service.retryReconciliation()
        try Data("{}".utf8).write(to: journal.appendingPathComponent("process.json"))
        do { try await service.retryReconciliation(); XCTFail("Ignored invalid process evidence") }
        catch { XCTAssertTrue(error.localizedDescription.contains("identity is unreadable")) }
        do { try await service.verify(configuration: .init(repository: root.path)); XCTFail("Verified an unreconciled journal") }
        catch { XCTAssertTrue(error.localizedDescription.contains("identity is unreadable")) }
        let status = await service.recoveryStatuses().first { $0.kind == .reconciliation }
        XCTAssertNil(status?.checkout); XCTAssertEqual(status?.journal?.resolvingSymlinksInPath(), journal.resolvingSymlinksInPath())
        do { try await service.detachCheckout(.selectedCheckout); XCTFail("Guessed current checkout") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no verified checkout target")) }
    }

    func testIdentityAndLogFailuresDrainFloodingWorkerAndPreserveOriginalError() async throws {
        for failure in ["identity", "log"] {
            let (root, _) = try recoveryFixture(), script = root.appendingPathComponent("flood.py")
            try """
            import contextlib,os,sys
            with contextlib.suppress(PermissionError): os.setsid()
            while True:
                os.write(1,b'x'*65536+b'\\n')
                os.write(2,b'e'*65536+b'\\n')
            """.write(to: script, atomically: true, encoding: .utf8)
            let worker = RequestWorkerProcess(script: script)
            if failure == "identity" { worker.beforeIdentityWrite = { Thread.sleep(forTimeInterval: 0.1); throw POSIXError(.ENOSPC) } }
            else { worker.beforeLogWrite = { throw POSIXError(.ENOSPC) } }
            let started = Date()
            do {
                for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent(failure)) {}
                XCTFail("Write failure succeeded")
            } catch { XCTAssertEqual(((error as? RequestWorkerSupervisionError)?.underlyingError as? POSIXError)?.code, .ENOSPC) }
            try await worker.waitForExit()
            XCTAssertLessThan(Date().timeIntervalSince(started), 10)
            XCTAssertFalse(worker.process.isRunning)
        }
    }

    func testOrphanRegistryVerifiesBirthIdentityBeforeStoppingValidationGroup() async throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("orphan-registry")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import contextlib,os,time\nwith contextlib.suppress(PermissionError): os.setsid()\nprint('ready',flush=True)\ntime.sleep(60)"]
        child.standardOutput = output
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        _ = output.fileHandleForReading.availableData
        let birth = try XCTUnwrap(RequestProcessIdentity(pid: child.processIdentifier))
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(birth)) as? [String: Any])
        value["seconds"] = birth.seconds + 1
        let registry = job.appendingPathComponent("children.json")
        try JSONSerialization.data(withJSONObject: [["leader": value, "members": [value]]]).write(to: registry)
        try RequestWorkerProcess.reconcileOrphan(in: job)
        XCTAssertTrue(child.isRunning, "A reused PID must not be signalled")
        value["seconds"] = birth.seconds
        try JSONSerialization.data(withJSONObject: [["leader": value, "members": [value]]]).write(to: registry)
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in:job)) { XCTAssertTrue($0 is RequestWorkerOwnershipError) }
        XCTAssertTrue(child.isRunning)
        try JSONSerialization.data(withJSONObject:["pid":birth.pid,"birth":value,"script":"fixture","directory":job.path]).write(to:job.appendingPathComponent("process.json"))
        try RequestWorkerProcess.reconcileOrphan(in: job)
        child.waitUntilExit()
        XCTAssertFalse(child.isRunning); XCTAssertFalse(FileManager.default.fileExists(atPath: registry.path))
    }

    func testCopiedCheckoutIDsDoNotCrossDetachAndStatusAdvances() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let original = root.appendingPathComponent("original"), copy = root.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        var config = ShaderRequestConfiguration(repository: original.path, enabled: true); config.checkoutID = "copied-id"
        try await service.initialize(configuration: config)
        let first = ShaderRequest(prompt: "Original", context: try context()), second = ShaderRequest(prompt: "Copy", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "A")
        config.repository = copy.path; try await service.initialize(configuration: config)
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "B")
        let before = await service.allJobs().first { $0.id == first.id }!
        try await service.detachCheckout(.request(first.id))
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first { $0.id == second.id }?.stage, .queued)
        let detached = try XCTUnwrap(jobs.first { $0.id == first.id })
        XCTAssertEqual(detached.stage, .failed); XCTAssertGreaterThan(detached.sequence, before.sequence)
        XCTAssertGreaterThanOrEqual(detached.updatedAt, before.updatedAt)
    }

    func testOrphanWithUnrecordedDescendantRetainsRegistryUntilOwnershipIsProven() async throws {
        let (root, _) = try recoveryFixture(), gate = root.appendingPathComponent("leader-gate")
        try Data().write(to: gate)
        let parent = Process(), output = Pipe()
        parent.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        parent.arguments = ["-u", "-c", """
        import subprocess,sys,time
        from pathlib import Path
        child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        print(child.pid,flush=True)
        while Path(sys.argv[1]).exists(): time.sleep(.005)
        """, gate.path]
        parent.standardOutput = output
        try parent.run()
        defer { if parent.isRunning { parent.terminate() } }
        let pid = try XCTUnwrap(Int32(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let leader = try XCTUnwrap(RequestProcessIdentity(pid: parent.processIdentifier))
        let child = try XCTUnwrap(RequestProcessIdentity(pid: pid))
        defer { RequestProcessIdentity.signal([child], SIGKILL) }
        let registry = root.appendingPathComponent("children.json")
        let leaderValue = try JSONSerialization.jsonObject(with: JSONEncoder().encode(leader))
        let childValue = try JSONSerialization.jsonObject(with: JSONEncoder().encode(child))
        try JSONSerialization.data(withJSONObject: [["leader": leaderValue, "members": [leaderValue]]]).write(to: registry)
        try JSONSerialization.data(withJSONObject:["pid":leader.pid,"birth":leaderValue,"script":"fixture","directory":root.path]).write(to:root.appendingPathComponent("process.json"))
        try FileManager.default.removeItem(at: gate); parent.waitUntilExit()
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in: root)) { XCTAssertTrue($0 is RequestWorkerTeardownError) }
        XCTAssertTrue(child.isCurrent); XCTAssertTrue(FileManager.default.fileExists(atPath: registry.path))
        try JSONSerialization.data(withJSONObject: [["leader": leaderValue, "members": [leaderValue, childValue]]]).write(to: registry)
        try RequestWorkerProcess.reconcileOrphan(in: root)
        XCTAssertFalse(child.isCurrent); XCTAssertFalse(FileManager.default.fileExists(atPath: registry.path))
    }

    func testLegacyDetachedHistoryWithoutLiveOwnerDoesNotDisableVerifiedCheckout() async throws {
        let (root, script) = try recoveryFixture(), original = try await recoveryService(root, script: script)
        _ = try initializeRecoveryGit(root)
        let request = ShaderRequest(prompt: "Historical", context: try context())
        _ = try await original.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await original.detachCheckout(.request(request.id))
        try FileManager.default.removeItem(at: root.appendingPathComponent("detached-checkouts.json"))
        let preferences = root.appendingPathComponent("preferences.json")
        var config = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: preferences))
        config.enabled = true; try JSONEncoder().encode(config).write(to: preferences)
        let restarted = try await recoveryService(root, script: script)
        let restored = await restarted.configurationValue()
        XCTAssertTrue(restored.enabled)
    }

    func testReconciliationRefusesSubmissionAndDetachUsesFailingCheckout() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let first = ShaderRequest(prompt: "Old checkout", context: try context()), second = ShaderRequest(prompt: "Current checkout", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "A")
        try await service.cancelQueued(first.id)
        let other = root.appendingPathComponent("other"); try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try await service.initialize(configuration: .init(repository: other.path, enabled: true))
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "B")
        let badMarker = root.appendingPathComponent(first.id.uuidString).appendingPathComponent("process.json")
        try Data("{}".utf8).write(to: badMarker)
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation } }
        let recovery = await service.recoveryStatuses().first { $0.kind == .reconciliation }
        XCTAssertEqual(recovery?.requestID, first.id)
        do {
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: .init(prompt: "Rejected", context: try context())), deviceID: "C")
            XCTFail("Accepted work during failed reconciliation")
        } catch { XCTAssertTrue(error.localizedDescription.contains("recovery required")) }
        try await service.detachCheckout(.recovery(try XCTUnwrap(recovery?.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: badMarker.path))
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.count, 2); XCTAssertEqual(jobs.first { $0.id == second.id }?.stage, .queued)
    }

    func testReconciliationTargetsPublicationStoredCheckoutAfterSelectionChanges() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let publication = root.appendingPathComponent("publication"), other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: publication, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let previous = ShaderRequestConfiguration(repository: root.path, enabled: true)
        try JSONEncoder().encode(previous).write(to: publication.appendingPathComponent("configuration.json"))
        let marker = publication.appendingPathComponent("process.json")
        try Data("{}".utf8).write(to: marker)
        try await service.initialize(configuration: .init(repository: other.path, enabled: true))
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation } }
        let recovery = await service.recoveryStatuses().first { $0.kind == .reconciliation }
        XCTAssertEqual(recovery?.repository, root.path); XCTAssertNil(recovery?.requestID)
        try await service.detachCheckout(.recovery(try XCTUnwrap(recovery?.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: publication.path).contains { $0.hasPrefix("detached-") })
    }

    func testPublicationEventsRetainFailureAcrossNextPreparingAndResolveOnSuccess() async throws {
        for _ in 0..<10 {
            let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate)
            let marker = try brokenReconciliation(f.root)
            var events = await f.service.publicationUpdates().makeAsyncIterator()
            _ = await events.next()
            let caller = Task { try await f.service.ensurePublication(force: true) }
            try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }; await f.service.resume()
            let failure = try await recoveryFailure(caller)
            let failed = await events.next()
            XCTAssertEqual(failed?.unresolvedFailure, failure)
            try FileManager.default.removeItem(at: marker)
            try await f.service.retryReconciliation()
            try await waitFor { await gate.entered }
            let preparing = await events.next()
            XCTAssertEqual(preparing?.operation.phase, .preparing); XCTAssertEqual(preparing?.unresolvedFailure, failure)
            await gate.release()
            try await waitFor { await f.service.publicationOperationStatus().revision != nil }
            var event = await events.next()
            while event?.operation.revision == nil { event = await events.next() }
            XCTAssertNil(event?.unresolvedFailure)
        }
    }

    func testCancelActivePublicationDoesNotReportFailureOrCancelQueuedJobs() async throws {
        for _ in 0..<10 {
            let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate)
            let queued = ShaderRequest(prompt: "Keep", context: try context())
            _ = try await f.service.control(operation: "requestSubmit", payload: .init(request: queued), deviceID: "TV")
            let caller = Task { try await f.service.ensurePublication(force: true) }
            await f.service.resume(); try await waitFor { await gate.entered }
            await f.service.cancelPublication(); await gate.release()
            do { try await caller.value; XCTFail("Cancelled caller succeeded") } catch is CancellationError {}
            try await waitFor { await f.service.publicationOperationStatus().phase == .idle }
            let operation = await f.service.publicationOperationStatus(), jobs = await f.service.allJobs()
            XCTAssertNil(operation.failure); XCTAssertEqual(jobs.first?.stage, .queued)
            XCTAssertEqual(try RequestWorkerOperation.read(in: f.root.appendingPathComponent("publication"))?.phase, .complete)
        }
    }

    func testUnchangedSelectionPreservesCheckoutIdentityAndPublicationGeneration() async throws {
        let (root, script) = try recoveryFixture(), authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        let catalog = DirectoryCatalog(directory:root.appendingPathComponent("catalog"))
        let service = ShaderRequestService(catalog:catalog,directory:root,workerScript:script)
        var config = ShaderRequestConfiguration(repository:authoring.path); config.checkoutID = "stable-checkout"
        try await service.initialize(configuration:config)
        _ = try await service.reloadRepository(authoring)
        var beforeEvents = await service.publicationUpdates().makeAsyncIterator()
        let beforeValue = await beforeEvents.next(), before = try XCTUnwrap(beforeValue)
        let preferences = try Data(contentsOf:root.appendingPathComponent("preferences.json"))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:authoring)
        let accepted = try await service.selectRepository(alias)
        var afterEvents = await service.publicationUpdates().makeAsyncIterator()
        let afterValue = await afterEvents.next(), after = try XCTUnwrap(afterValue)
        XCTAssertEqual(accepted.checkoutID,"stable-checkout");XCTAssertEqual(before.generation,after.generation)
        XCTAssertEqual(before.publication?.sequence,after.publication?.sequence)
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("preferences.json")),preferences)
        let reloaded = try await service.reloadRepository(alias)
        XCTAssertEqual(reloaded.configuration.checkoutID,"stable-checkout")
    }

    func testPublicationCallbackEligibilityRequiresInstalledRevisionAndGeneration() async throws {
        let (root, script) = try recoveryFixture(), authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        let catalog = DirectoryCatalog(directory:root.appendingPathComponent("catalog"))
        let service = ShaderRequestService(catalog:catalog,directory:root,workerScript:script)
        try await service.initialize(configuration:.init(repository:authoring.path))
        _ = try await service.reloadRepository(authoring)
        var events = await service.publicationUpdates().makeAsyncIterator()
        let eventValue = await events.next(), event = try XCTUnwrap(eventValue), status = try XCTUnwrap(event.publication)
        let valid = await service.isCurrentPublication(status,generation:event.generation); XCTAssertTrue(valid)
        try Data("// different source\n".utf8).write(to:authoring.appendingPathComponent("shaders/plasma/body.metal"))
        _ = try await catalog.reload(from:authoring)
        let stale = await service.isCurrentPublication(status,generation:event.generation); XCTAssertFalse(stale)
        let wrongGeneration = await service.isCurrentPublication(status,generation:UUID()); XCTAssertFalse(wrongGeneration)
    }

    func testRecoveryOnlyStateAllowsDisablingRequests() async throws {
        let (root, script) = try recoveryFixture()
        let journal = root.appendingPathComponent("setup")
        let entry = RequestRecoveryStore.Entry(journal:RequestPaths.canonical(journal),requestID:nil,configuration:nil,disposition:.resume,message:"Needs recovery")
        var store = RequestRecoveryStore();store.entries[entry.journal] = entry
        try JSONEncoder().encode(store).write(to:root.appendingPathComponent("recovery.json"))
        let service = ShaderRequestService(catalog:DirectoryCatalog(directory:root.appendingPathComponent("catalog")),directory:root,workerScript:script)
        try await service.initialize(configuration:.init(repository:root.path,enabled:true))
        let allowed = await service.canDisableRequests();XCTAssertTrue(allowed)
        try await service.disable()
        let config = await service.configurationValue();XCTAssertFalse(config.enabled)
    }

    func testFinalWorkerRetirementPublishesDisableEligibilityAfterCompletedDelivery() async throws {
        let (root, script) = try recoveryFixture(), gate = RecoveryGate(), observations = DisableEligibilityRecorder()
        let authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
        try """
        import json,sys
        print(json.dumps({'event':'preparePublication','requiredPreviewShaderIDs':[]}),flush=True)
        assert json.loads(sys.stdin.readline())['ok']
        print(json.dumps({'event':'result','result':{'outputKind':'edited','shaderID':'plasma','changed':False,'summary':'Published','approximations':[]}}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, waitForWorker: { process in try await process.waitForExit(); try await gate.wait() })
        await service.suspend(); try await service.start(configuration: .init(repository: authoring.path, enabled: true))
        let request = ShaderRequest(prompt: "Complete", context: try context())
        let stream = await service.updates()
        let observer = Task {
            for await jobs in stream {
                let allowed = await service.canDisableRequests()
                await observations.record(allowed, completed: jobs.first { $0.id == request.id }?.stage == .completed)
            }
        }
        defer { observer.cancel(); Task { await gate.release() } }
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume(); try await waitFor { await gate.hasEntered }
        let result = await service.allJobs().first?.result
        _ = try await service.control(operation: "requestActivated", payload: .init(requestID: request.id, sourceHash: result?.deliveredSourceHash), deviceID: "TV")
        try await waitFor { await observations.completedWhileBlocked }
        await gate.release()
        try await waitFor { await observations.lastAllowed }
    }

    func testMissingPackagedProcessRuntimeReportsSetupFailure() async throws {
        let (root, _) = try recoveryFixture(), script = root.appendingPathComponent("copied-worker.py")
        try FileManager.default.copyItem(at: XCTUnwrap(RequestWorkerProcess.bundledScript), to: script)
        let worker = RequestWorkerProcess(script: script)
        var failure: RequestWorkerEvent?
        do {
            for try await event in worker.run(mode: "preflight", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {
                if event.event == "failure" { failure = event }
            }
            XCTFail("Missing runtime launched successfully")
        } catch { XCTAssertTrue(error is ShaderRequestError && error.localizedDescription.contains("process runtime is missing or unreadable")) }
        try await worker.waitForExit()
        XCTAssertTrue(failure?.message?.contains("process runtime is missing or unreadable") == true)
        XCTAssertEqual(failure?.recoveryRequired, false)
    }

    func testPersistentObservationFailureRetainsCauseAfterSettlementRecovers() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import time
        print('{"event":"ready"}',flush=True)
        time.sleep(60)
        """.write(to: script, atomically: true, encoding: .utf8)
        let probe = NativeObservationProbe(failures: 3)
        let worker = RequestWorkerProcess(script: script, groups: .init(group: { try probe.observe($0) }))
        do {
            for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {}
            XCTFail("Persistent observation failure was ignored")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Repeated process observation failure"))
            XCTAssertEqual((error as? RequestWorkerSupervisionError)?.retryable, true)
        }
        try await worker.waitForExit()
    }

    func testRetiredWorkerRootDoesNotAuthorizeUnknownOrphanDescendants() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("retired-root")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import subprocess,sys; p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);print(p.pid,flush=True);sys.stdin.read()"]
        child.standardInput = input; child.standardOutput = output
        try child.run()
        let helperPID = try XCTUnwrap(Int32(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let helper = try XCTUnwrap(RequestProcessIdentity(pid: helperPID))
        defer { RequestProcessIdentity.signal([helper],SIGKILL); if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let birth = try XCTUnwrap(RequestProcessIdentity(pid: child.processIdentifier))
        let marker: [String: Any] = ["pid":birth.pid,"birth":["pid":birth.pid,"seconds":birth.seconds,"microseconds":birth.microseconds],"script":"fixture.py","directory":job.path]
        let file = job.appendingPathComponent("process.json")
        try JSONSerialization.data(withJSONObject:marker).write(to:file)
        try input.fileHandleForWriting.close(); child.waitUntilExit()
        let probe = NativeObservationProbe()
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in:job,groups:.init(now:{probe.now},wait:{probe.advance($0)})))
        XCTAssertTrue(helper.isCurrent); XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
    }

    func testNativeObservationRetriesOutsideOwnershipLock() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import contextlib,os,json,time
        with contextlib.suppress(PermissionError):os.setsid()
        print(json.dumps({'event':'preflight'}),flush=True)
        time.sleep(1)
        """.write(to: script, atomically: true, encoding: .utf8)
        let probe = NativeObservationProbe(failures: 2)
        let worker = RequestWorkerProcess(script: script, groups: .init(group: { try probe.observe($0) }))
        for try await _ in worker.run(mode: "preflight", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {}
        try await worker.waitForExit()
        XCTAssertGreaterThanOrEqual(probe.calls, 3)
    }

    func testStopAndLogDrainingDoNotWaitForGroupEnumeration() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import contextlib,os,signal,sys,time
        with contextlib.suppress(PermissionError):os.setsid()
        def stop(*args):
            print('stopped during observation',file=sys.stderr,flush=True)
            sys.exit(0)
        signal.signal(signal.SIGTERM,stop)
        print('ready',file=sys.stderr,flush=True)
        while True:
            print('observation heartbeat',file=sys.stderr,flush=True)
            time.sleep(.01)
        """.write(to: script, atomically: true, encoding: .utf8)
        let probe = NativeObservationProbe(held: true)
        let job = root.appendingPathComponent("job")
        let worker = RequestWorkerProcess(script: script, groups: .init(group: { try probe.observe($0) }))
        let consuming = Task { do { for try await _ in worker.run(mode: "preflight", configuration: .init(repository: root.path), directory: job) {} } catch {} }
        defer { probe.release(); consuming.cancel(); worker.stop() }
        try await waitFor { probe.entered && ((try? String(contentsOf: job.appendingPathComponent("worker-stderr.log"), encoding: .utf8).contains("ready")) == true) }
        let stopped = expectation(description: "Stop returns before observation is released")
        DispatchQueue.global().async { worker.stop(); stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 1)
        XCTAssertThrowsError(try worker.reply(true))
        let log = job.appendingPathComponent("worker-stderr.log")
        let size = try Data(contentsOf: log).count
        try await waitFor { (try? Data(contentsOf: log).count) ?? 0 > size }
        probe.release(); await consuming.value
        try await worker.waitForExit()
    }

    func testOrphanEnumerationFailureRetainsMarkerAndTerminatesVerifiedRoot() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("orphan")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let child = Process(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import contextlib,os,time\nwith contextlib.suppress(PermissionError):os.setsid()\nprint('ready',flush=True);time.sleep(60)"]
        child.standardOutput = pipe; try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        _ = pipe.fileHandleForReading.availableData
        let birth = try XCTUnwrap(RequestProcessIdentity(pid: child.processIdentifier))
        let marker: [String: Any] = ["pid": birth.pid, "birth": ["pid":birth.pid,"seconds":birth.seconds,"microseconds":birth.microseconds], "script":"fixture.py", "directory":job.path]
        let file = job.appendingPathComponent("process.json")
        try JSONSerialization.data(withJSONObject: marker).write(to: file)
        let probe = NativeObservationProbe(failures: Int.max)
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in: job, groups: .init(group: { try probe.observe($0) }, now: { probe.now }, wait: { probe.advance($0) })))
        child.waitUntilExit()
        XCTAssertFalse(birth.isCurrent); XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testOlderCommandBudgetCannotBackdateWorkerRootEscalation() async throws {
        let (root, script) = try recoveryFixture(), bundled = try XCTUnwrap(RequestWorkerProcess.bundledScript)
        try """
        import importlib.util,json,os,signal,sys,time,uuid
        from pathlib import Path
        spec=importlib.util.spec_from_file_location('w',\(String(reflecting:bundled.path)))
        w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
        job=Path(sys.argv[3]);anchor=w.process_identity(os.getpid())
        w.save_registry(job/'children.json',[{'leader':anchor,'members':[anchor]}])
        now=w.process_clock();budget=w.Termination().record();budget.update(startedAt=now-6,deadline=now+4)
        status=w.new_status(anchor,str(uuid.uuid4()));status.update(state='draining',termination=budget,pipeDrainComplete=True,processesSettled=True)
        w.save_process_json(job/'supervision.json',status)
        def stop(*a):
            (job/'interrupted').touch()
            raise SystemExit(0)
        signal.signal(signal.SIGTERM,stop)
        print(json.dumps({'event':'ready'}),flush=True)
        while True:time.sleep(.01)
        """.write(to:script,atomically:true,encoding:.utf8)
        let probe = SignalRecordingProbe(), worker = RequestWorkerProcess(script:script,groups:.init(signal:{probe.signal($0,$1)}))
        let job = root.appendingPathComponent("job")
        do {
            for try await event in worker.run(mode:"run",configuration:.init(repository:root.path),directory:job) {
                if event.event == "ready" { worker.stop() }
            }
        } catch is CancellationError {}
        try await worker.waitForExit()
        XCTAssertTrue(FileManager.default.fileExists(atPath:job.appendingPathComponent("interrupted").path))
        XCTAssertEqual(probe.signals(for:worker.process.processIdentifier),[SIGTERM])
    }

    func testUnverifiedWorkerBirthNeverReleasesCheckoutExecution() async throws {
        let (root, script) = try recoveryFixture(), marker = root.appendingPathComponent("executed")
        try "from pathlib import Path;Path(\(String(reflecting:marker.path))).touch()".write(to:script,atomically:true,encoding:.utf8)
        let worker = RequestWorkerProcess(script:script,groups:.init(identity:{_ in nil}))
        do {
            for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:root.appendingPathComponent("job")) {}
            XCTFail("Unverified launch succeeded")
        } catch { XCTAssertTrue(error is RequestWorkerSupervisionError) }
        try await worker.waitForExit()
        XCTAssertFalse(worker.process.isRunning);XCTAssertFalse(FileManager.default.fileExists(atPath:marker.path))
    }

    func testCancellationBeforeRegistrationClosesWorkerLaunchGate() async throws {
        let (root, script) = try recoveryFixture(), gate = PausedIdentityProbe(), marker = root.appendingPathComponent("executed")
        try "from pathlib import Path;Path(\(String(reflecting:marker.path))).touch()".write(to:script,atomically:true,encoding:.utf8)
        let worker = RequestWorkerProcess(script:script)
        worker.beforeIdentityWrite = { gate.armOnce(); _ = gate.identity(getpid()) }
        let consuming = Task { do { for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:root.appendingPathComponent("job")) {} } catch {} }
        defer { gate.release();worker.stop();consuming.cancel() }
        try await waitFor { gate.entered }
        worker.stop();gate.release();await consuming.value;try await worker.waitForExit()
        XCTAssertFalse(worker.process.isRunning);XCTAssertFalse(FileManager.default.fileExists(atPath:marker.path))
    }

    func testUnknownWorkerMarkerCannotCancelLiveRegisteredCommand() async throws {
        let (root, script) = try recoveryFixture(), bundled = try XCTUnwrap(RequestWorkerProcess.bundledScript)
        let job = root.appendingPathComponent("job"), work = root.appendingPathComponent("retained.bin"), bytes = Data([0,255,13,10])
        try bytes.write(to:work)
        try """
        import importlib.util,os,sys
        from pathlib import Path
        spec=importlib.util.spec_from_file_location('w',\(String(reflecting:bundled.path)))
        w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
        class Worker:
            def __init__(self,*a):self.request={'id':'fixture'};self.checkpoint={};self.directory=Path(sys.argv[3])
            def perform(self):
                with w.ManagedChild([sys.executable,'-c',"import time;time.sleep(60)"],self.directory,dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.directory))) as child:
                    self.directory.joinpath('ready').touch()
                    list(child.output_chunks())
                    if child.command_returncode:raise w.OperationalError('Command was killed beneath live worker')
            def clean(self):self.directory.parent.joinpath('retained.bin').write_bytes(b'DISCARDED')
        w.Worker=Worker;w.main()
        """.write(to:script,atomically:true,encoding:.utf8)
        let worker = RequestWorkerProcess(script:script)
        let consuming = Task { do { for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:job) {} } catch {} }
        defer { worker.stop();consuming.cancel() }
        try await waitFor { FileManager.default.fileExists(atPath:job.appendingPathComponent("ready").path) }
        try Data("{".utf8).write(to:job.appendingPathComponent("process.json"))
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in:job)) { XCTAssertTrue($0 is RequestWorkerOwnershipError) }
        XCTAssertTrue(worker.process.isRunning);XCTAssertEqual(try Data(contentsOf:work),bytes)
        worker.stop();await consuming.value;try await worker.waitForExit()
        XCTAssertEqual(try Data(contentsOf:work),bytes)
    }

    func testNativeRecoveryGetsFreshBudgetAndIgnoresLegacyDeadline() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("deadline")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let child = Process(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);print('ready',flush=True);time.sleep(60)"]
        child.standardOutput = pipe; try child.run(); _ = pipe.fileHandleForReading.availableData
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let anchor = try XCTUnwrap(RequestProcessIdentity(pid: child.processIdentifier))
        let identity: [String: Any] = ["pid":anchor.pid,"seconds":anchor.seconds,"microseconds":anchor.microseconds]
        try JSONSerialization.data(withJSONObject: [["leader":identity,"members":[identity]]]).write(to: job.appendingPathComponent("children.json"))
        var status: [String: Any] = ["formatVersion":2,"sessionID":UUID().uuidString,"revision":1,"clock":"darwin-uptime-raw",
            "supervisor":identity,"state":"draining","processesSettled":false,"pipeDrainComplete":false,"deadline":0.5]
        let file = job.appendingPathComponent("supervision.json")
        try JSONSerialization.data(withJSONObject: status).write(to: file)
        XCTAssertNil(try RequestProcessIdentity.observe(in: job).evidenceError)
        status["formatVersion"] = 1
        try JSONSerialization.data(withJSONObject: status).write(to: file)
        XCTAssertNil(try RequestProcessIdentity.observe(in: job).evidenceError)
        status["formatVersion"] = 2
        try JSONSerialization.data(withJSONObject: status).write(to: file)
        try JSONSerialization.data(withJSONObject:["pid":anchor.pid,"birth":identity,"script":"fixture.py","directory":job.path]).write(to:job.appendingPathComponent("process.json"))
        let probe = NativeObservationProbe()
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in: job, groups: .init(now: { probe.now }, wait: { probe.advance($0) })))
        XCTAssertGreaterThanOrEqual(probe.now,5); XCTAssertLessThanOrEqual(probe.now,10)
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        child.waitUntilExit(); XCTAssertFalse(anchor.isCurrent)
    }

    func testSupervisorRetirementRequiresFreshQuiescentGroupObservation() throws {
        let child = Process(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import time;print('ready',flush=True);time.sleep(60)"]
        child.standardOutput = pipe; try child.run(); _ = pipe.fileHandleForReading.availableData
        let work = try XCTUnwrap(RequestProcessIdentity(pid: child.processIdentifier))
        child.terminate(); child.waitUntilExit()
        let anchor = try XCTUnwrap(RequestProcessIdentity(pid: getpid()))
        XCTAssertEqual(RequestProcessIdentity.shutdownTargets([anchor], sessions: [anchor:[anchor,work]], signal: SIGKILL), [])
        XCTAssertEqual(RequestProcessIdentity.shutdownTargets([anchor], sessions: [anchor:[anchor]], signal: SIGKILL, allowOwnerRetirement: false), [])
        XCTAssertEqual(RequestProcessIdentity.shutdownTargets([anchor], sessions: [anchor:[anchor]], signal: SIGKILL), [anchor])
    }

    func testDeadSupervisorCannotSuppressTermForKnownWork() throws {
        let child = Process(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import time;print('ready',flush=True);time.sleep(60)"]
        child.standardOutput = pipe; try child.run(); _ = pipe.fileHandleForReading.availableData
        let anchor = try XCTUnwrap(RequestProcessIdentity(pid: child.processIdentifier))
        child.terminate(); child.waitUntilExit()
        let work = try XCTUnwrap(RequestProcessIdentity(pid: getpid()))
        XCTAssertEqual(RequestProcessIdentity.shutdownTargets([work], sessions: [anchor:[anchor,work]], signal: SIGTERM), [work])
    }

    func testNativeWorkerAcceptsSuccessfulCommandWithLateHelperAndRetainedSupervisor() async throws {
        let (root, script) = try recoveryFixture()
        let bundled = try XCTUnwrap(RequestWorkerProcess.bundledScript)
        try """
        import contextlib,importlib.util,json,os,sys
        from pathlib import Path
        with contextlib.suppress(PermissionError): os.setsid()
        spec=importlib.util.spec_from_file_location('w',\(String(reflecting: bundled.path)))
        w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
        job=Path(sys.argv[3]);env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(job))
        code="import subprocess,sys;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)']);Path(sys.argv[1]).write_text(str(p.pid));print('finished')"
        result=w.managed_run([sys.executable,'-c',code,str(job/'late-helper')],job,env,5,None)
        assert result.returncode==0
        print(json.dumps({'event':'preflight'}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let job = root.appendingPathComponent("native-supervisor"), process = RequestWorkerProcess(script: script)
        var ready = false
        for try await event in process.run(mode: "preflight", configuration: .init(repository: root.path), directory: job) {
            if event.event == "preflight" { ready = true }
        }
        try await process.waitForExit(); XCTAssertTrue(ready)
        let pid = try XCTUnwrap(Int32(String(contentsOf: job.appendingPathComponent("late-helper"), encoding: .utf8)))
        XCTAssertNil(RequestProcessIdentity(pid: pid))
        for name in ["process.json", "children.json", "supervision.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent(name).path))
        }
    }

    func testWorkerRecoveryFailureRetainsPatchWithoutDiscardIntent() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import json,sys
        from pathlib import Path
        job=Path(sys.argv[3]);(job/'owned-patch').write_bytes(b'keep these bytes')
        print(json.dumps({'event':'failure','message':'External pipe ownership unresolved','recoveryRequired':True}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Keep recovery work", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .resume && !$0.isRunning } }
        let job = root.appendingPathComponent(request.id.uuidString)
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("owned-patch")), Data("keep these bytes".utf8))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
        XCTAssertNotEqual(rows.first?["cleanupPending"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
        let store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertEqual(store.entries[RequestPaths.canonical(job)]?.disposition, .resume)
    }

    func testDetachPreventsScheduledDiscardAndIncludesJournalCreatedWhileDraining() async throws {
        for _ in 0..<10 {
            let (root, script) = try recoveryFixture(), gate = RequestPreparationGate()
            let seed = try await recoveryService(root, script: script)
            let config = ShaderRequestConfiguration(repository: root.path, enabled: true)
            let request = ShaderRequest(prompt: "Keep unpublished work", context: try context())
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await seed.cancelQueued(request.id)
            let job = root.appendingPathComponent(request.id.uuidString), patch = job.appendingPathComponent("owned-patch")
            let bytes = Data("unpublished work\r\n".utf8); try bytes.write(to: patch)
            let journal = root.appendingPathComponent("journal.json")
            var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
            records[0]["cleanupPending"] = true
            try JSONSerialization.data(withJSONObject: records).write(to: journal)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                directory: root, workerScript: script, prepareCleanup: { await gate.hold() })
            await service.suspend(); try await service.start(configuration: config); await service.resume()
            try await waitFor { await gate.entered }
            let detach = Task { try await service.detachCheckout(.request(request.id)) }
            try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .detach } }
            let publication = root.appendingPathComponent("publication")
            try FileManager.default.createDirectory(at: publication, withIntermediateDirectories: true)
            try JSONEncoder().encode(config).write(to: publication.appendingPathComponent("configuration.json"))
            try Data("{}".utf8).write(to: publication.appendingPathComponent("process.json"))
            await gate.release(); try await detach.value
            XCTAssertEqual(try Data(contentsOf: patch), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: job.appendingPathComponent("cleanup-started").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: publication.appendingPathComponent("process.json").path))
            let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
        }
    }

    func testDetachReconcilesCanonicalJournalOnlyOnceAcrossDirectoryAlias() async throws {
        let (root, script) = try recoveryFixture(), visits = JournalVisitRecorder()
        let alias = root.appendingPathComponent("alias"), setup = root.appendingPathComponent("setup")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        let config = ShaderRequestConfiguration(repository: root.path)
        try JSONEncoder().encode(config).write(to: setup.appendingPathComponent("configuration.json"))
        let entry = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(setup), requestID: nil,
            configuration: config, disposition: .resume, message: "Retained")
        var store = RequestRecoveryStore(); store.entries[entry.journal] = entry
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: alias, workerScript: script, reconcileWorker: { await visits.record($0) })
        try await service.initialize(configuration: config)
        try await service.detachCheckout(.recovery(entry.id))
        let count = await visits.count(setup); XCTAssertEqual(count, 1)
    }

    func testDetachCancelsVerificationBeforeWorkerLaunchAndWaitsForLease() async throws {
        for iteration in 0..<10 {
            let (root, script) = try recoveryFixture(), gate = RequestPreparationGate()
            let sentinel = root.appendingPathComponent("unexpected-worker")
            try "from pathlib import Path; Path(\(String(reflecting: sentinel.path))).touch()".write(to: script, atomically: true, encoding: .utf8)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
                workerScript: script, reconcileWorker: { _ in await gate.hold() })
            try await service.initialize(configuration: .init(repository: root.path))
            if iteration.isMultiple(of: 2) {
                await service.resume()
                try await waitFor { await gate.entered }
            }
            let verify = Task { try await service.verify(configuration: .init(repository: root.path)) }
            try await waitFor { await gate.entered }
            try await waitFor { await !service.canDisableRequests() }
            let detach = Task { try await service.detachCheckout(.selectedCheckout) }
            try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .detach } }
            do { _ = try await service.selectRepository(root.appendingPathComponent("other")); XCTFail("Selection stole the reserved detach lease") } catch {}
            await gate.release()
            do { try await verify.value; XCTFail("Cancelled verification succeeded") } catch is CancellationError {}
            try await detach.value
            XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
            let config = await service.configurationValue(); XCTAssertFalse(config.enabled)
        }
    }

    func testDetachCancelsActivePublicationBeforeTakingItsLease() async throws {
        let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate)
        await f.service.resume()
        let publication = Task { try await f.service.ensurePublication(force: true) }
        try await waitFor { await gate.entered }
        let detach = Task { try await f.service.detachCheckout(.selectedCheckout) }
        try await waitFor { await f.service.recoveryStatuses().contains { $0.disposition == .detach } }
        await gate.release()
        do { try await publication.value; XCTFail("Detached publication succeeded") } catch is CancellationError {}
        try await detach.value
        let config = await f.service.configurationValue(); XCTAssertFalse(config.enabled)
        let recoveries = await f.service.recoveryStatuses(); XCTAssertTrue(recoveries.isEmpty)
    }

    func testUnknownReconciliationDoesNotInheritAnotherEntriesCheckoutAndDetachUsesExactEntry() async throws {
        let (root, script) = try recoveryFixture(), publication = root.appendingPathComponent("publication"), setup = root.appendingPathComponent("setup")
        for journal in [publication, setup] { try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true) }
        let first = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(publication), requestID: nil,
            configuration: .init(repository: root.appendingPathComponent("old-checkout").path), disposition: .resume, message: "Old failure")
        var store = RequestRecoveryStore(); store.entries[first.journal] = first
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        try Data("{}".utf8).write(to: setup.appendingPathComponent("process.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, reconcileWorker: { folder in
                if folder.lastPathComponent == "setup" { throw ShaderRequestError.unavailable("Unknown setup owner") }
            })
        try await service.initialize(configuration: .init(repository: root.path))
        do { try await service.retryReconciliation(); XCTFail("Unknown target reconciled") } catch {}
        let statuses = await service.recoveryStatuses()
        let unknown = try XCTUnwrap(statuses.first { $0.journal?.lastPathComponent == "setup" })
        XCTAssertNil(unknown.checkout)
        do { try await service.detachCheckout(.recovery(unknown.id)); XCTFail("Unknown target detached") } catch {}
        try await service.detachCheckout(.recovery(first.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: setup.appendingPathComponent("process.json").path))
        let remaining = await service.recoveryStatuses(); XCTAssertEqual(remaining.count,1); XCTAssertNil(remaining.first?.checkout)
    }

    func testLegacyPipeEvidenceSurvivesMissingRegistryAndRequiresExplicitDetach() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("legacy-pipes")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let marker = job.appendingPathComponent("supervision.json")
        let value: [String: Any] = ["formatVersion":1,"supervisor":["pid":Int32.max,"seconds":1,"microseconds":0],
            "state":"failed","failureKind":"pipeDrain","failure":"Unresolved external pipes","recoveryRequired":true]
        let bytes = try JSONSerialization.data(withJSONObject:value)
        try bytes.write(to:marker)
        let observation = try RequestProcessIdentity.observe(in:job)
        XCTAssertNotNil(observation.evidenceError)
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in:job)) { XCTAssertTrue($0 is RequestWorkerEvidenceError) }
        XCTAssertEqual(try Data(contentsOf:marker),bytes)
    }

    func testMalformedRegistryIsEvidenceErrorWithoutTeardownTimeout() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("malformed-registry")
        try FileManager.default.createDirectory(at:job,withIntermediateDirectories:true)
        let marker = job.appendingPathComponent("children.json"), bytes = Data("{".utf8)
        try bytes.write(to:marker)
        let probe = NativeObservationProbe()
        XCTAssertThrowsError(try RequestWorkerProcess.reconcileOrphan(in:job,groups:.init(now:{probe.now},wait:{probe.advance($0)}))) {
            XCTAssertTrue($0 is RequestWorkerEvidenceError)
        }
        XCTAssertEqual(probe.now,0); XCTAssertEqual(try Data(contentsOf:marker),bytes)
    }

    func testDetachArchivesMalformedChildEvidenceAndPreservesWork() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root,script:script)
        let request = ShaderRequest(prompt:"Preserve work",context:try context())
        _ = try await initial.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        try await initial.cancelQueued(request.id)
        let job = root.appendingPathComponent(request.id.uuidString), marker = job.appendingPathComponent("children.json")
        let work = root.appendingPathComponent("unpublished.txt"), bytes = Data([0,255,10,13])
        try bytes.write(to:work);try Data("{".utf8).write(to:marker)
        let service = try await recoveryService(root,script:script)
        try await service.detachCheckout(.request(request.id))
        XCTAssertEqual(try Data(contentsOf:work),bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:marker.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:job.path).contains{$0.hasPrefix("detached-")})
    }

    func testWorkerIsInterruptedBeforeNativeDescendantTermination() async throws {
        let (root, script) = try recoveryFixture(), bundled = try XCTUnwrap(RequestWorkerProcess.bundledScript)
        let work = root.appendingPathComponent("retained.bin"), original = Data([0,255,13,10])
        try original.write(to:work)
        try """
        import importlib.util,os,sys
        from pathlib import Path
        spec=importlib.util.spec_from_file_location('w',\(String(reflecting:bundled.path)))
        w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
        class Worker:
            def __init__(self,config,directory):
                self.request={'id':'test'};self.checkpoint={};self.directory=Path(directory)
                self.work=Path(config['repository'])/'retained.bin'
            def perform(self):
                code="import signal,sys,time,json;signal.signal(signal.SIGTERM,lambda *a:sys.exit(7));print(json.dumps(dict(event='ready')),flush=True);time.sleep(60)"
                with w.ManagedChild([sys.executable,'-c',code],self.directory,dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.directory))) as child:
                    for line in child.lines(''):print(line,flush=True)
                    if child.command_returncode:raise w.OperationalError('Command was killed before worker interruption')
            def clean(self,*args,**kwargs):self.work.write_bytes(b'ordinary failure cleanup')
        w.Worker=Worker;w.main()
        """.write(to:script,atomically:true,encoding:.utf8)
        let probe = WorkerCancellationProbe(), worker = RequestWorkerProcess(script:script,groups:.init(signal:{probe.signal($0,$1)}))
        worker.afterObservationCommit = { probe.observe($0) }
        let consuming = Task { do { for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:root.appendingPathComponent("job")) {} } catch {} }
        defer { consuming.cancel();worker.stop() }
        try await waitFor { probe.hasDescendants }
        let pid = worker.process.processIdentifier
        worker.stop();await consuming.value;try await worker.waitForExit()
        XCTAssertEqual(probe.firstPID,pid)
        XCTAssertEqual(try Data(contentsOf:work),original)
    }

    func testSettlementBudgetValidatesClockAndStartsFreshRecovery() throws {
        let boot = UUID().uuidString.lowercased(), original = RequestSettlementBudget(now:100,boot:boot)
        let fresh = RequestSettlementBudget(now:111,boot:boot)
        XCTAssertEqual(fresh.deadline,121);XCTAssertNotEqual(fresh.attemptID,original.attemptID)
        var invalid = original;invalid.deadline = .infinity;XCTAssertFalse(invalid.valid)
        invalid.deadline = 100000;XCTAssertFalse(invalid.valid)
        XCTAssertNotNil(RequestSettlementBudget.bootIdentity)
    }

    func testIdentityObservationDoesNotHoldCancellationOrReplyLock() async throws {
        let (root, script) = try recoveryFixture(), probe = PausedIdentityProbe()
        try """
        import json,signal,sys,time
        signal.signal(signal.SIGTERM,lambda *args:sys.exit(0))
        while True:
            print('identity heartbeat',file=sys.stderr,flush=True)
            time.sleep(.01)
        """.write(to:script,atomically:true,encoding:.utf8)
        let job = root.appendingPathComponent("job"), worker = RequestWorkerProcess(script:script,groups:.init(identity:{probe.identity($0)}))
        worker.afterObservationCommit = { _ in probe.armOnce() }
        let consuming = Task { do { for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:job) {} } catch {} }
        defer { probe.release();worker.stop();consuming.cancel() }
        try await waitFor { probe.entered }
        let stopped = expectation(description:"Stop does not wait for proc identity lookup")
        DispatchQueue.global().async { worker.stop();stopped.fulfill() }
        await fulfillment(of:[stopped],timeout:1)
        XCTAssertThrowsError(try worker.reply(true))
        let log = job.appendingPathComponent("worker-stderr.log"), size = try Data(contentsOf:log).count
        try await waitFor { (try? Data(contentsOf:log).count) ?? 0 > size }
        probe.release();await consuming.value;try await worker.waitForExit()
    }

    func testDetachCompletesAfterActiveWorkerRetiresWithEvidenceError() async throws {
        let (root, script) = try recoveryFixture()
        let service = ShaderRequestService(catalog:DirectoryCatalog(directory:root.appendingPathComponent("catalog")),directory:root,
            workerScript:script,waitForWorker:{ process in
                try await process.waitForExit()
                throw RequestWorkerEvidenceError(cause:"Retired worker has unverifiable evidence")
            })
        await service.suspend();try await service.start(configuration:.init(repository:root.path,enabled:true))
        let request = ShaderRequest(prompt:"Retain exact bytes",context:try context()), job = root.appendingPathComponent(request.id.uuidString)
        _ = try await service.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        let work = job.appendingPathComponent("changes.patch"), bytes = Data([0,255,13,10])
        try bytes.write(to:work);await service.resume()
        try await waitFor { FileManager.default.fileExists(atPath:job.appendingPathComponent("worker-started").path) }
        try await service.detachCheckout(.request(request.id))
        XCTAssertEqual(try Data(contentsOf:work),bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("cleanup-started").path))
        let remaining = await service.recoveryStatuses();XCTAssertTrue(remaining.isEmpty)
        let configuration = await service.configurationValue();XCTAssertFalse(configuration.enabled)
        let acknowledgements = try JSONDecoder().decode([DetachedCheckoutAcknowledgement].self,from:Data(contentsOf:root.appendingPathComponent("detached-checkouts.json")))
        XCTAssertTrue(acknowledgements.contains{$0.requestID == request.id})
    }

    private func injectSupervisionFaults(_ script: URL, mode: String, count: Int, retryable: Bool = true) throws {
        let source = try String(contentsOf: script, encoding: .utf8)
        let prefix = """
        import json,sys
        from pathlib import Path
        mode=sys.argv[1]; job=Path(sys.argv[3])
        if mode==\(String(reflecting:mode)):
            counter=job/'supervision-launches'
            count=int(counter.read_text())+1 if counter.exists() else 1
            counter.write_text(str(count))
            limit=job.parent/'supervision-fault-limit'
            if count<=int(limit.read_text()):
                print(json.dumps(dict(event='failure',failureKind='supervision',retryable=\(retryable ? "True" : "False"),recoveryRequired=False,message='Injected supervision fault')),flush=True)
                raise SystemExit(1)
        """
        try (prefix + "\n" + source).write(to:script,atomically:true,encoding:.utf8)
        try String(count).write(to:script.deletingLastPathComponent().appendingPathComponent("supervision-fault-limit"),atomically:true,encoding:.utf8)
    }

    func testVerifyRetriesSettledSupervisionFaultOnce() async throws {
        let (root, script) = try recoveryFixture()
        try injectSupervisionFaults(script,mode:"preflight",count:1)
        let service = try await recoveryService(root,script:script,enabled:false)
        await service.resume()
        try await service.verify(configuration:.init(repository:root.path))
        let job = root.appendingPathComponent("setup")
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"2")
        XCTAssertEqual(try RequestWorkerOperation.read(in:job)?.phase,.complete)
        let recoveries = await service.recoveryStatuses();XCTAssertTrue(recoveries.isEmpty)
    }

    func testRequestSupervisionRetryExhaustionPreservesWorkAndManualRetryResetsIt() async throws {
        let (root, script) = try recoveryFixture()
        var source = try String(contentsOf:script,encoding:.utf8)
        let last = try XCTUnwrap(source.range(of:"while True: time.sleep(.005)",options:.backwards))
        source.replaceSubrange(last,with:"emit('clarification',question='Choose output',options=['A','B'])")
        try source.write(to:script,atomically:true,encoding:.utf8)
        try injectSupervisionFaults(script,mode:"run",count:2)
        let service = try await recoveryService(root,script:script)
        let request = ShaderRequest(prompt:"Preserve work",context:try context())
        _ = try await service.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        let job = root.appendingPathComponent(request.id.uuidString), patch = job.appendingPathComponent("changes.patch"), bytes = Data([0,255,13,10])
        try bytes.write(to:patch);await service.resume()
        try await waitFor { (try? RequestWorkerOperation.read(in:job)?.phase) == .paused }
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"2")
        XCTAssertEqual(try Data(contentsOf:patch),bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("cleanup-started").path))
        let resumed = try await recoveryService(root,script:script)
        await resumed.resume()
        try await waitFor { !(await resumed.recoveryStatuses()).isEmpty }
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"2")
        try "0".write(to:root.appendingPathComponent("supervision-fault-limit"),atomically:true,encoding:.utf8)
        let gitdir = try initializeRecoveryGit(root)
        try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": RequestPaths.canonical(job)]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
        try await resumed.retryReconciliation()
        try await waitFor { await resumed.allJobs().first?.stage == .awaitingClarification }
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"3")
        XCTAssertEqual(try Data(contentsOf:patch),bytes)
    }

    func testMalformedImplementationReplyLimitPausesUntilExplicitRetryRecovery() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: false)
    }

    func testInterruptedMalformedReplyLimitResetsOnFirstExplicitRetry() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: true)
    }

    func testOversizedLegacyReplyCheckpointResetsOnFirstExplicitRetry() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: true, oversizedLegacy: true)
    }

    func testEscapedActivationRepairResetsReplyAllowanceBeforeNativePause() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: true, escapedRepair: true)
    }

    func testRevokedReplyPauseDiscardsWithoutRetryRecovery() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: false, revokePaused: true)
    }

    func testRevokedLegacyReplyPauseDiscardsAfterRestart() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: false, revokePaused: true, restartRevoked: true)
    }

    private func revokedCleanupFixture(includeUnrelatedRequest: Bool = false, includeSecondRevokedRequest: Bool = false) async throws
        -> (root: URL, script: URL, configuration: ShaderRequestConfiguration, revoked: URL, unrelated: URL?) {
        let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root)
        var configuration = ShaderRequestConfiguration(repository: root.path, model: "fixture", enabled: true)
        let identity = UUID().uuidString
        configuration.checkoutID = identity
        try identity.write(to: gitdir.appendingPathComponent("holodeck-checkout-id"), atomically: true, encoding: .utf8)
        let seed = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                                        directory: root, workerScript: script)
        addTeardownBlock { await seed.suspend() }
        await seed.suspend()
        try await seed.start(configuration: configuration)
        var store = RequestRecoveryStore(), jobs: [URL] = []
        for device in includeUnrelatedRequest || includeSecondRevokedRequest ? ["A", "B"] : ["A"] {
            let request = ShaderRequest(prompt: "A request from TV " + device, context: try context())
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: device)
            let job = root.appendingPathComponent(request.id.uuidString), key = RequestPaths.canonical(job)
            let revoked = device == "A" || includeSecondRevokedRequest
            var entry = RequestRecoveryStore.Entry(journal: key, requestID: request.id, configuration: configuration,
                                                  disposition: revoked ? .cleanup : .resume, message: "Recovery for TV " + device)
            if revoked { entry.cleanupAfterRevocation = true }
            store.entries[key] = entry; jobs.append(job)
            try Data("preserved".utf8).write(to: job.appendingPathComponent("owned-patch"))
        }
        let journal = root.appendingPathComponent("journal.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        for index in rows.indices {
            var status = try XCTUnwrap(rows[index]["status"] as? [String: Any])
            if status["deviceID"] as? String == "A" || includeSecondRevokedRequest {
                rows[index]["revoked"] = true; rows[index]["cleanupPending"] = true
                status["stage"] = "failed"
            } else { status["stage"] = "repairing" }
            rows[index]["status"] = status
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: journal, options: .atomic)
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"), options: .atomic)
        return (root, script, configuration, jobs[0], jobs.dropFirst().first)
    }

    func testRevokedCleanupLeavesUnrelatedResumeAndRetainedResultForExplicitRecovery() async throws {
        let f = try await revokedCleanupFixture(includeUnrelatedRequest: true), resume = try XCTUnwrap(f.unrelated)
        let result = f.root.appendingPathComponent("publication")
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        var resumeOperation = try RequestWorkerOperation.begin(mode: "run", configuration: f.configuration, in: resume)
        resumeOperation.phase = .paused; try resumeOperation.save(in: resume)
        let resultOperation = try RequestWorkerOperation.begin(mode: "publication", configuration: f.configuration, in: result)
        let recoveryFile = f.root.appendingPathComponent("recovery.json"), resultKey = RequestPaths.canonical(result)
        var stored = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        stored.entries[resultKey] = .init(journal: resultKey, configuration: f.configuration, disposition: .retainResult, message: "Retire the saved result")
        try JSONEncoder().encode(stored).write(to: recoveryFile, options: .atomic)
        let service = try await recoveryService(f.root, script: f.script)
        addTeardownBlock { await service.suspend() }
        await service.resume()
        let publication = Task { try await service.ensurePublication() }
        let backstop = Task {
            try await Task.sleep(for: .seconds(8))
            publication.cancel()
        }
        defer { backstop.cancel() }
        do { try await publication.value; XCTFail("Unrelated recovery did not block publication") }
        catch { XCTAssertTrue(error is ShaderRequestPublicationFailure, "\(error)") }
        let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        XCTAssertEqual(saved.entries.mapValues(\.id), stored.entries.mapValues(\.id))
        XCTAssertEqual(saved.entries[RequestPaths.canonical(resume)]?.disposition, .resume)
        XCTAssertEqual(saved.entries[resultKey]?.disposition, .retainResult)
        XCTAssertEqual(try RequestWorkerOperation.read(in: resume)?.phase, .paused)
        XCTAssertEqual(try RequestWorkerOperation.read(in: result)?.id, resultOperation.id)
        XCTAssertEqual(try RequestWorkerOperation.read(in: result)?.phase, .initial)
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first { $0.deviceID == "B" }?.stage, .repairing)
        for job in [f.revoked, resume] {
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("cleanup-started")))
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("worker-started")))
        }
    }

    private func recordInterruptedOwner(_ job: URL, in root: URL, checkout: URL) throws -> UUID {
        let id = try XCTUnwrap(UUID(uuidString: job.lastPathComponent))
        let marker = try initializeRecoveryGit(checkout).appendingPathComponent("holodeck-request-owner.json")
        let journal = root.appendingPathComponent("journal.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        let index = try XCTUnwrap(records.firstIndex { ($0["status"] as? [String: Any])?["id"] as? String == id.uuidString })
        if RequestPaths.canonical(checkout) != RequestPaths.canonical(root) {
            var configuration = try XCTUnwrap(records[index]["configuration"] as? [String: Any])
            configuration["repository"] = checkout.path
            configuration.removeValue(forKey: "checkoutID")
            records[index]["configuration"] = configuration
            try JSONSerialization.data(withJSONObject: records).write(to: journal, options: .atomic)
        }
        let key = RequestPaths.canonical(job), recoveryFile = root.appendingPathComponent("recovery.json")
        var store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        store.entries[key] = nil
        try JSONEncoder().encode(store).write(to: recoveryFile, options: .atomic)
        try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "directory": key]).write(to: marker, options: .atomic)
        return id
    }

    func testRevokedCleanupDoesNotHoldAnInterruptedOwnerInAnotherCheckout() async throws {
        let f = try await revokedCleanupFixture(includeUnrelatedRequest: true), unrelated = try XCTUnwrap(f.unrelated)
        let owner = try recordInterruptedOwner(unrelated, in: f.root, checkout: f.root.appendingPathComponent("other-checkout"))
        let service = try await recoveryService(f.root, script: f.script)
        addTeardownBlock { await service.suspend() }
        await service.resume()
        try await waitFor { RequestProcessIdentity.evidenceExists(unrelated.appendingPathComponent("worker-started")) }
        let status = await service.allJobs().first { $0.id == owner }
        XCTAssertEqual(status?.stage, .implementing)
        let retained = try JSONDecoder().decode(RequestRecoveryStore.self,
            from: Data(contentsOf: f.root.appendingPathComponent("recovery.json")))
        XCTAssertTrue(retained.entries.isEmpty)
    }

    func testRevokedCleanupReportsSameCheckoutConflictOnTheRevokedRequest() async throws {
        let f = try await revokedCleanupFixture(includeUnrelatedRequest: true), unrelated = try XCTUnwrap(f.unrelated)
        let owner = try recordInterruptedOwner(unrelated, in: f.root, checkout: f.root)
        let revoked = try XCTUnwrap(UUID(uuidString: f.revoked.lastPathComponent))
        let service = try await recoveryService(f.root, script: f.script)
        addTeardownBlock { await service.suspend() }
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains {
            $0.requestID == revoked && !$0.isRunning && $0.message.contains("does not belong to this request")
        } }
        let retained = try JSONDecoder().decode(RequestRecoveryStore.self,
            from: Data(contentsOf: f.root.appendingPathComponent("recovery.json")))
        XCTAssertEqual(Set(retained.entries.values.compactMap(\.requestID)), [revoked])
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first { $0.id == owner }?.stage, .repairing)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("cleanup-started")))
    }

    func testDetachingAnotherCheckoutRestoresAnInterruptedRevokedCleanupAdmission() async throws {
        let f = try await revokedCleanupFixture(includeUnrelatedRequest: true), unrelated = try XCTUnwrap(f.unrelated)
        let owner = try recordInterruptedOwner(unrelated, in: f.root, checkout: f.root.appendingPathComponent("other-checkout"))
        let gate = RequestPreparationGate(), visits = JournalVisitRecorder()
        let target = RequestPaths.canonical(f.revoked)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: f.root.appendingPathComponent("catalog")),
            directory: f.root, workerScript: f.script, reconcileWorker: { journal in
                if RequestPaths.canonical(journal) == target {
                    await visits.record(journal)
                    await gate.hold()
                }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            })
        addTeardownBlock { await gate.release(); await service.suspend() }
        try await service.start(configuration: f.configuration)
        try await waitFor { await gate.entered }
        let detachment = Task { try await service.detachCheckout(.request(owner)) }
        defer { Task { await gate.release() }; detachment.cancel() }
        try await waitFor { await service.recoveryStatuses().contains { $0.disposition == .detach && $0.requestID == owner } }
        await gate.release()
        try await detachment.value
        try await waitFor { await !service.hasPendingCleanup() }
        let reconciliations = await visits.count(f.revoked)
        XCTAssertGreaterThan(reconciliations, 1)
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("cleanup-started")))
        let retained = try JSONDecoder().decode(RequestRecoveryStore.self,
            from: Data(contentsOf: f.root.appendingPathComponent("recovery.json")))
        XCTAssertTrue(retained.entries.isEmpty)
    }

    func testRevokedCleanupAllowsAbsentOperationButDoesNotLoopOnCorruptEvidence() async throws {
        let f = try await revokedCleanupFixture(), visits = JournalVisitRecorder()
        let operation = f.revoked.appendingPathComponent(RequestWorkerOperation.filename)
        let corrupt = Data("{".utf8)
        try corrupt.write(to: operation)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: f.root.appendingPathComponent("catalog")),
            directory: f.root, workerScript: f.script, reconcileWorker: { journal in
                await visits.record(journal); try RequestWorkerProcess.reconcileOrphan(in: journal)
            })
        addTeardownBlock { await service.suspend() }
        await service.suspend()
        try await service.start(configuration: f.configuration)
        await service.resume()
        try await waitFor {
            await service.recoveryStatuses().contains { !$0.isRunning && $0.message.contains("operation journal is unreadable") }
        }
        let visitsAfterFailure = await visits.count(f.revoked)
        XCTAssertGreaterThan(visitsAfterFailure, 0)
        for _ in 0..<3 {
            await service.resume()
            do { try await service.ensurePublication(); XCTFail("Corrupt evidence did not block publication") }
            catch { XCTAssertTrue(error is ShaderRequestPublicationFailure) }
        }
        let autoVisits = await visits.count(f.revoked)
        XCTAssertEqual(autoVisits, visitsAfterFailure)
        XCTAssertEqual(try Data(contentsOf: operation), corrupt)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("cleanup-started")))

        // Once the malformed file is removed, there was no bound operation to rebuild.
        await service.suspend()
        try FileManager.default.removeItem(at: operation)
        try await service.retryReconciliation(replayTrusted: false)
        await service.resume()
        try await waitFor { await !service.hasPendingCleanup() }
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("cleanup-started")))
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("owned-patch")))
        XCTAssertEqual(try RequestWorkerOperation.read(in: f.revoked)?.phase, .complete)
    }

    func testRevokedCleanupAutomaticallyDiscardsWithoutOperationJournal() async throws {
        let f = try await revokedCleanupFixture()
        XCTAssertNil(try RequestWorkerOperation.read(in: f.revoked))
        let service = try await recoveryService(f.root, script: f.script)
        addTeardownBlock { await service.suspend() }
        await service.resume()
        try await waitFor { await !service.hasPendingCleanup() }
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("cleanup-started")))
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(f.revoked.appendingPathComponent("worker-started")))
        XCTAssertEqual(try RequestWorkerOperation.read(in: f.revoked)?.phase, .complete)
    }

    func testSecondRevocationDuringRecoverySettlementDiscardsInsteadOfResuming() async throws {
        let f = try await revokedCleanupFixture(includeUnrelatedRequest: true), second = try XCTUnwrap(f.unrelated)
        let gate = RequestPreparationGate()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: f.root.appendingPathComponent("catalog")),
            directory: f.root, workerScript: f.script, reconcileWorker: { journal in
                if RequestPaths.canonical(journal) == RequestPaths.canonical(second) { await gate.hold() }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            })
        addTeardownBlock { await gate.release(); await service.suspend() }
        await service.suspend()
        try await service.start(configuration: f.configuration)
        let recovery = Task { try await service.retryReconciliation(replayTrusted: false) }
        defer { Task { await gate.release() }; recovery.cancel() }
        try await waitFor { await gate.entered }
        try await service.revoke("B")
        let during = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: f.root.appendingPathComponent("recovery.json")))
        XCTAssertEqual(during.entries[RequestPaths.canonical(second)]?.disposition, .cleanup)
        XCTAssertEqual(during.entries[RequestPaths.canonical(second)]?.cleanupAfterRevocation, true)
        await gate.release()
        try await recovery.value
        await service.resume()
        try await waitFor { await !service.hasPendingCleanup() }
        for job in [f.revoked, second] {
            XCTAssertTrue(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("cleanup-started")))
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("worker-started")))
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("owned-patch")))
        }
    }

    func testExplicitReplyRecoveryWaitsForAnIndependentAutomaticPhase() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: true, overlap: true)
    }

    func testExplicitReplyRecoveryWaitsForAHeldTrustedReceipt() async throws {
        try await assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: true, held: true)
    }

    func testExplicitRecoveryKeepsACompatibleHeldReceipt() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let pass = UUID()
        addTeardownBlock { await service.finishTrustedRecovery(pass: pass); await service.suspend() }
        let held = try await service.trustedRecoveryOutcome(pass: pass)
        XCTAssertTrue(held.completed)
        let original = await service.localRecoveryPhaseCount
        try await service.retryReconciliation(replayTrusted: false)
        let generation = await service.localRecoveryPhaseCount
        let outcome = await service.validateTrustedRecovery(held, pass: pass)
        XCTAssertEqual(generation, original)
        XCTAssertTrue(outcome.completed)
    }

    func testUnreadableReplyJournalRetainsOnlyTheFailedRecoveryEntry() async throws {
        let (root, script) = try recoveryFixture()
        let bad = root.appendingPathComponent("unreadable"), good = root.appendingPathComponent("settled")
        for folder in [bad, good] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let config = ShaderRequestConfiguration(repository: root.path, enabled: true)
        _ = try RequestWorkerOperation.begin(mode: "run", configuration: config, in: bad)
        _ = try RequestWorkerOperation.begin(mode: "publication", configuration: config, in: good)
        try Data("{".utf8).write(to: bad.appendingPathComponent(RequestWorkerOperation.replyStateFilename))
        let badKey = RequestPaths.canonical(bad), goodKey = RequestPaths.canonical(good)
        var recovery = RequestRecoveryStore()
        recovery.entries[badKey] = .init(journal: badKey, configuration: config, disposition: .resume, message: "Inspect reply state")
        recovery.entries[goodKey] = .init(journal: goodKey, configuration: config, disposition: .retainResult, message: "Retire result")
        let saved = root.appendingPathComponent("recovery.json")
        try JSONEncoder().encode(recovery).write(to: saved)
        let service = try await recoveryService(root, script: script)
        addTeardownBlock { await service.suspend() }
        do {
            try await service.retryReconciliation(replayTrusted: false)
            XCTFail("Unreadable reply journal reported success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(badKey))
            XCTAssertFalse(error.localizedDescription.contains(goodKey))
        }
        let recovered = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: saved))
        XCTAssertEqual(Set(recovered.entries.keys), [badKey])
        XCTAssertTrue(recovered.entries[badKey]?.message.contains("Cannot read the request's saved reply allowance") == true)
        XCTAssertEqual(try RequestWorkerOperation.read(in: good)?.phase, .complete)
        XCTAssertEqual(try RequestWorkerOperation.read(in: bad)?.phase, .initial)
    }

    func testParkedWorkerFailureKeepsCandidateAndAllowsNextRequest() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import json, sys
        from pathlib import Path
        mode, _, path = sys.argv[1:4]
        job = Path(path)
        if mode == 'discard':
            (job/'candidate-checkpoint.json').unlink(missing_ok=True)
            print(json.dumps(dict(event='discarded')), flush=True)
        elif json.loads((job/'request.json').read_text())['prompt'] == 'Retain work':
            (job/'candidate-checkpoint.json').write_text('parked edits')
            print(json.dumps(dict(event='failure', failureKind='requestFailedWithFilesRetained',
                recoveryRequired=False, message='Reviewer unavailable; candidate retained')), flush=True)
            raise SystemExit(1)
        else:
            print(json.dumps(dict(event='clarification', question='Continue?', options=[])), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script)
        addTeardownBlock { await service.suspend() }
        let first = ShaderRequest(prompt: "Retain work", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV")
        let job = root.appendingPathComponent(first.id.uuidString)
        await service.resume()
        try await waitFor { await service.allJobs().first?.stage == .failed }
        let second = ShaderRequest(prompt: "Continue", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "TV")
        try await waitFor { await service.allJobs().contains { $0.id == second.id && $0.stage == .awaitingClarification } }
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first { $0.id == first.id }?.message, "Reviewer unavailable; candidate retained")
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("candidate-checkpoint.json"), encoding: .utf8), "parked edits")
    }

    func testExhaustedReplyAllowanceRequiresTheCurrentOperationAndAttempt() throws {
        let (root, _) = try recoveryFixture()
        let operation = try RequestWorkerOperation.begin(mode: "run", configuration: .init(repository: root.path), in: root)
        let checkpoint = root.appendingPathComponent("checkpoint.json")
        func writeFailures(operationID: UUID, attemptID: String, count: Int) throws {
            let failures: [String: Any] = ["operationID": operationID.uuidString, "attemptID": attemptID,
                                           "count": count, "diagnostic": "Invalid reply"]
            try JSONSerialization.data(withJSONObject: ["attemptID": "initial", "implementationReplyFailures": failures])
                .write(to: checkpoint, options: .atomic)
        }
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeFailures(operationID: UUID(), attemptID: "initial", count: 3)
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeFailures(operationID: operation.id, attemptID: "older repair", count: 3)
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeFailures(operationID: operation.id, attemptID: "initial", count: 2)
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeFailures(operationID: operation.id, attemptID: "initial", count: 3)
        XCTAssertTrue(try XCTUnwrap(operation.exhaustedReplyDiagnostic(in: root)).contains("Invalid reply"))
        let stateFile = root.appendingPathComponent(RequestWorkerOperation.replyStateFilename)
        func writeState(operationID: UUID, attemptID: String, exhausted: Bool) throws {
            try JSONSerialization.data(withJSONObject: ["version": 1, "operationID": operationID.uuidString,
                "attemptID": attemptID, "count": 1, "exhausted": exhausted, "diagnostic": "Worker chose to pause"])
                .write(to: stateFile, options: .atomic)
        }
        try writeState(operationID: UUID(), attemptID: "initial", exhausted: true)
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeState(operationID: operation.id, attemptID: "older repair", exhausted: true)
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeState(operationID: operation.id, attemptID: "initial", exhausted: false)
        XCTAssertNil(try operation.exhaustedReplyDiagnostic(in: root))
        try writeState(operationID: operation.id, attemptID: "initial", exhausted: true)
        XCTAssertEqual(try operation.exhaustedReplyDiagnostic(in: root), "Worker chose to pause")

        var completed = operation
        completed.phase = .complete
        completed.replyLimitMessage = "Stale pause"
        try completed.save(in: root)
        XCTAssertNil(try completed.exhaustedReplyDiagnostic(in: root))
        try RequestWorkerOperation.restartPaused(in: root, exhaustedReplyOperationID: completed.id)
        XCTAssertEqual(try RequestWorkerOperation.read(in: root)?.id, completed.id)
        try RequestWorkerOperation.retire(in: root)
        XCTAssertNil(try RequestWorkerOperation.read(in: root)?.replyLimitMessage)
    }

    private func assertExhaustedReplyAllowanceRequiresExplicitRetry(beforeNativePause: Bool, oversizedLegacy: Bool = false,
        overlap: Bool = false, held: Bool = false, escapedRepair: Bool = false, revokePaused: Bool = false,
        restartRevoked: Bool = false) async throws {
        let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root)
        var configuration = ShaderRequestConfiguration(repository: root.path, model: "fixture", enabled: true)
        let checkoutID = UUID().uuidString
        configuration.checkoutID = checkoutID
        try checkoutID.write(to: gitdir.appendingPathComponent("holodeck-checkout-id"), atomically: true, encoding: .utf8)
        try """
        import json, sys
        from pathlib import Path
        config = json.loads(Path(sys.argv[2]).read_text())
        job = Path(sys.argv[3])
        if sys.argv[1] == 'discard':
            assert \(revokePaused ? "True" : "False"), 'Paused candidate was discarded'
            (job/'candidate-checkpoint.json').unlink()
            (job/'discarded').touch()
            print(json.dumps(dict(event='discarded')),flush=True)
            raise SystemExit(0)
        launches = job/'launches'
        operation = config['workerOperationID']
        if not launches.exists():
            launches.write_text(operation)
            interrupted = \(beforeNativePause ? "True" : "False")
            if interrupted:
                oversized = \(oversizedLegacy ? "True" : "False")
                if oversized:
                    checkpoint = dict(attemptID='initial', commitManifest='x'*(2*1024*1024))
                    (job/'checkpoint.json').write_text(json.dumps(checkpoint))
                else:
                    repair = job/'repair.json'
                    attempt = json.loads(repair.read_text())['attemptID'] if repair.exists() else 'initial'
                    state = dict(version=1, attemptID=attempt, operationID=operation, count=3, exhausted=True,
                                 diagnostic='Codex returned 3 consecutive malformed replies. Choose Retry Recovery.')
                    (job/'implementation-reply-state.json').write_text(json.dumps(state))
            kind = 'checkoutCleanup' if interrupted else 'malformedImplementationReply'
            print(json.dumps(dict(event='failure',failureKind=kind,retryable=False,
              recoveryRequired=interrupted,message='Codex returned 3 consecutive malformed replies. Choose Retry Recovery.')),flush=True)
            raise SystemExit(1)
        assert operation != launches.read_text(), 'Unexpected automatic retry of exhausted operation'
        launches.write_text(launches.read_text() + ' ' + operation)
        print(json.dumps(dict(event='clarification',question='Choose output',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        func start(reconcile: @escaping @Sendable (URL) async throws -> Void = { try RequestWorkerProcess.reconcileOrphan(in: $0) }) async throws -> ShaderRequestService {
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
                                               directory: root, workerScript: script, reconcileWorker: reconcile)
            addTeardownBlock { await service.suspend() }
            await service.suspend()
            try await service.start(configuration: configuration)
            return service
        }
        let service = try await start()
        let request = ShaderRequest(prompt: "Preserve work", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let job = root.appendingPathComponent(request.id.uuidString), patch = job.appendingPathComponent("candidate-checkpoint.json")
        let launches = job.appendingPathComponent("launches"), bytes = Data(#"{"patch":"b2xk","untracked":{}}"#.utf8)
        try bytes.write(to: patch)
        if escapedRepair {
            let diagnostic = String(repeating: "\u{1}", count: RequestActivationRepair.diagnosticByteLimit)
            let encoded = try RequestActivationRepair(shaderID: "alpha", diagnostic: diagnostic).encoded()
            XCTAssertGreaterThan(encoded.count, CatalogLimits.headBytes)
            try encoded.write(to: job.appendingPathComponent(RequestActivationRepair.filename))
        }
        await service.resume()
        let phase: RequestWorkerOperation.Phase = beforeNativePause ? .initial : .paused
        try await waitFor {
            let statuses = await service.recoveryStatuses()
            return statuses.contains { $0.message.contains("3 consecutive malformed replies") && !$0.isRunning } &&
                (try? RequestWorkerOperation.read(in: job)?.phase) == phase
        }
        XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.phase, phase)
        let original = try String(contentsOf: launches, encoding: .utf8)

        if revokePaused {
            try await waitFor { !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")) }
            if restartRevoked { await service.suspend() }
            try await service.revoke("TV")
            let cleanupService: ShaderRequestService
            if restartRevoked {
                let url = root.appendingPathComponent("recovery.json")
                let key = RequestPaths.canonical(job)
                var store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: url))
                XCTAssertEqual(store.entries[key]?.disposition, .cleanup)
                store.entries[key]?.disposition = .resume
                store.entries[key]?.cleanupAfterRevocation = nil
                try JSONEncoder().encode(store).write(to: url, options: .atomic)
                cleanupService = try await start()
                await cleanupService.resume()
            } else { cleanupService = service }
            try await waitFor {
                guard FileManager.default.fileExists(atPath: job.appendingPathComponent("discarded").path) else { return false }
                return await !cleanupService.hasPendingCleanup()
            }
            XCTAssertEqual(try String(contentsOf: launches, encoding: .utf8), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: patch.path))
            let statuses = await cleanupService.recoveryStatuses()
            XCTAssertFalse(statuses.contains { $0.requestID == request.id })
            return
        }

        await service.suspend()
        let gate = RequestPreparationGate()
        let gateFile = root.appendingPathComponent("gate-recovery")
        let recoveryFile = root.appendingPathComponent("recovery.json")
        let independent = RequestPaths.canonical(root.appendingPathComponent(UUID().uuidString))
        if overlap {
            var recovery = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            recovery.entries[independent] = .init(journal: independent, disposition: .retainResult, message: "Independent recovery")
            try JSONEncoder().encode(recovery).write(to: recoveryFile, options: .atomic)
        }
        let restarted = try await start { journal in
            if RequestPaths.canonical(journal) == RequestPaths.canonical(job),
               FileManager.default.fileExists(atPath: gateFile.path) { await gate.hold() }
            try RequestWorkerProcess.reconcileOrphan(in: journal)
        }
        await restarted.resume()
        try await waitFor { await restarted.recoveryStatuses().contains { $0.requestID == request.id } }
        let automatic: TrustedLocalRecovery
        var explicit: Task<Void, Error>?
        if overlap {
            try Data().write(to: gateFile)
            let automaticTask = Task { try await restarted.trustedRecoveryOutcome() }
            defer { Task { await gate.release() }; automaticTask.cancel() }
            try await waitFor { await gate.entered }
            explicit = Task { try await restarted.retryReconciliation() }
            try await waitFor { await restarted.explicitLocalRecoveryRequested }
            XCTAssertEqual(try String(contentsOf: launches, encoding: .utf8), original)
            try FileManager.default.removeItem(at: gateFile)
            await gate.release()
            automatic = try await automaticTask.value
        } else if held {
            let pass = UUID()
            addTeardownBlock { await restarted.finishTrustedRecovery(pass: pass) }
            automatic = try await restarted.trustedRecoveryOutcome(pass: pass)
            let cancelled = Task { try await restarted.retryReconciliation() }
            addTeardownBlock { cancelled.cancel() }
            try await waitFor { await restarted.explicitLocalRecoveryRequested }
            cancelled.cancel()
            do { try await cancelled.value; XCTFail("Cancelled retry succeeded") } catch is CancellationError {}
            let retry = Task { try await restarted.retryReconciliation() }
            addTeardownBlock { retry.cancel() }
            try await waitFor { await restarted.explicitLocalRecoveryRequested }
            XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.phase, phase)
            XCTAssertEqual(try String(contentsOf: launches, encoding: .utf8), original)
            let unchanged = await restarted.validateTrustedRecovery(automatic, pass: pass)
            XCTAssertTrue(unchanged.completed)
            await restarted.finishTrustedRecovery(pass: pass)
            try await retry.value
        } else {
            automatic = try await restarted.trustedRecoveryOutcome()
        }
        XCTAssertTrue(automatic.completed)
        if let explicit {
            try await explicit.value
            let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
            XCTAssertNil(saved.entries[independent])
        } else if !held {
            XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.phase, phase)
            XCTAssertEqual(try String(contentsOf: launches, encoding: .utf8), original)
            let statuses = await restarted.recoveryStatuses()
            XCTAssertTrue(statuses.contains { $0.requestID == request.id })
            try await restarted.retryReconciliation()
        }
        XCTAssertEqual(try Data(contentsOf: patch), bytes)
        try await waitFor { await restarted.allJobs().first?.stage == .awaitingClarification }
        let operations = try String(contentsOf: launches, encoding: .utf8).split(separator: " ")
        XCTAssertEqual(operations.count, 2)
        XCTAssertEqual(operations.first.map(String.init), original)
        XCTAssertNotEqual(operations.first, operations.last)
        XCTAssertEqual(try Data(contentsOf: patch), bytes)
    }

    func testPersistenceSupervisionFailurePausesWithoutAutomaticRetry() async throws {
        let (root, script) = try recoveryFixture()
        try injectSupervisionFaults(script,mode:"run",count:2,retryable:false)
        let service = try await recoveryService(root,script:script)
        let request = ShaderRequest(prompt:"Retain on persistence failure",context:try context())
        _ = try await service.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        let job = root.appendingPathComponent(request.id.uuidString), patch = job.appendingPathComponent("changes.patch"), bytes = Data([0,255,13,10])
        try bytes.write(to:patch);await service.resume()
        try await waitFor { (try? RequestWorkerOperation.read(in:job)?.phase) == .paused }
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"1")
        XCTAssertEqual(try Data(contentsOf:patch),bytes)
        let statuses = await service.recoveryStatuses();XCTAssertTrue(statuses.contains{$0.disposition == .resume})
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("cleanup-started").path))
    }

    func testCleanupRetriesSupervisionFaultWithoutLosingCleanupIntent() async throws {
        let (root, script) = try recoveryFixture()
        try injectSupervisionFaults(script,mode:"discard",count:1)
        let initial = try await recoveryService(root,script:script)
        let request = ShaderRequest(prompt:"Cleanup",context:try context())
        _ = try await initial.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        try await initial.cancelQueued(request.id)
        let file = root.appendingPathComponent("journal.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [[String:Any]])
        records[0]["cleanupPending"] = true
        try JSONSerialization.data(withJSONObject:records).write(to:file)
        let job = root.appendingPathComponent(request.id.uuidString)
        try Data("owned".utf8).write(to:job.appendingPathComponent("owned-patch"))
        let service = try await recoveryService(root,script:script)
        await service.resume()
        try await waitFor {
            let pending = await service.hasPendingCleanup()
            return (try? RequestWorkerOperation.read(in:job)?.phase) == .complete && !pending
        }
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"2")
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("owned-patch").path))
        let pending = await service.hasPendingCleanup();XCTAssertFalse(pending)
    }

    func testPublicationRetriesSettledSupervisionFaultOnce() async throws {
        let f = try await publicationRecoveryFixture()
        try injectSupervisionFaults(f.script,mode:"publication",count:1)
        await f.service.resume()
        try await f.service.ensurePublication(force:true)
        let job = f.root.appendingPathComponent("publication")
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"2")
        XCTAssertEqual(try RequestWorkerOperation.read(in:job)?.phase,.complete)
        let recovery = await f.service.recoveryStatuses();XCTAssertTrue(recovery.isEmpty)
    }

    func testOperationJournalSurvivesRestartAndRejectsUnverifiableMetadata() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("operation")
        var initial = try RequestWorkerOperation.begin(mode:"run",configuration:.init(repository:root.path),in:job)
        initial.phase = .retryPending;try initial.save(in:job)
        let pending = try RequestWorkerOperation.begin(mode:"run",configuration:.init(repository:root.path),in:job)
        XCTAssertEqual(pending.id,initial.id);XCTAssertEqual(pending.phase,.retryPending)
        try RequestWorkerOperation.encodedConfiguration(.init(repository:root.path),id:initial.id).write(to:job.appendingPathComponent("configuration.json"))
        initial.phase = .retryRunning;try initial.save(in:job)
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode:"run",configuration:.init(repository:root.path),in:job))
        XCTAssertEqual(try RequestWorkerOperation.read(in:job)?.phase,.paused)
        try RequestWorkerOperation.restartPaused(in:job)
        XCTAssertNotEqual(try RequestWorkerOperation.read(in:job)?.id,initial.id)
        XCTAssertEqual(try RequestWorkerOperation.expectedID(in:job),try RequestWorkerOperation.read(in:job)?.id)
        let marker = job.appendingPathComponent(RequestWorkerOperation.filename)
        try Data("{".utf8).write(to:marker)
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode:"run",configuration:.init(repository:root.path),in:job))
        try FileManager.default.removeItem(at:marker)
        try FileManager.default.createSymbolicLink(at:marker,withDestinationURL:root.appendingPathComponent("missing"))
        XCTAssertThrowsError(try RequestWorkerOperation.read(in:job))
        try FileManager.default.removeItem(at:marker)
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode:"run",configuration:.init(repository:root.path),in:job)) { XCTAssertTrue($0.localizedDescription.contains("missing")) }
    }

    func testPipeUncertaintyDoesNotOverwriteRegistryOrInventItsCause() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("evidence")
        try FileManager.default.createDirectory(at:job,withIntermediateDirectories:true)
        try Data("{".utf8).write(to:job.appendingPathComponent("children.json"))
        let value: [String:Any] = ["formatVersion":2,"sessionID":UUID().uuidString,"revision":1,"clock":"darwin-uptime-raw",
            "supervisor":["pid":Int32.max,"seconds":1,"microseconds":0],"state":"failed","failureKind":"supervision",
            "failure":"Unrelated supervisor problem","recoveryRequired":true,"pipeDrainComplete":false,"processesSettled":true]
        try JSONSerialization.data(withJSONObject:value).write(to:job.appendingPathComponent("supervision.json"))
        let observation = try RequestProcessIdentity.observe(in:job)
        XCTAssertEqual(observation.evidenceErrors.count,2)
        XCTAssertTrue(observation.evidenceError?.contains("registry is unreadable") == true)
        XCTAssertTrue(observation.evidenceError?.contains("Output pipe completion is unverified") == true)
        XCTAssertFalse(observation.evidenceError?.contains("Unrelated supervisor problem") == true)
    }

    func testEvidenceOnlyRetirementPerformsFreshFinalObservation() async throws {
        let (root, script) = try recoveryFixture(), probe = EmptyObservationProbe()
        try """
        from pathlib import Path
        import sys
        Path(sys.argv[3]).joinpath('children.json').write_text('{')
        """.write(to:script,atomically:true,encoding:.utf8)
        let worker = RequestWorkerProcess(script:script)
        worker.afterObservationCommit = { identities in if identities.isEmpty { probe.observe() } }
        do {
            for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:root.appendingPathComponent("job")) {}
            XCTFail("Malformed evidence was removed")
        } catch { XCTAssertTrue(error is RequestWorkerEvidenceError) }
        XCTAssertGreaterThanOrEqual(probe.count,2)
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("job/children.json").path))
    }

    func testOrphanReconciliationUsesInjectedBirthsAndSignalsThroughout() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("fake-orphan")
        try FileManager.default.createDirectory(at:job,withIntermediateDirectories:true)
        func identity(_ pid: Int32) throws -> RequestProcessIdentity {
            try JSONDecoder().decode(RequestProcessIdentity.self,from:JSONSerialization.data(withJSONObject:["pid":pid,"seconds":1,"microseconds":0]))
        }
        let worker = try identity(Int32.max-1), command = try identity(Int32.max-2), probe = InjectedOwnershipProbe([worker,command])
        try JSONSerialization.data(withJSONObject:["pid":worker.pid,"birth":["pid":worker.pid,"seconds":1,"microseconds":0],"script":"fixture","directory":job.path]).write(to:job.appendingPathComponent("process.json"))
        try JSONSerialization.data(withJSONObject:[["leader":["pid":command.pid,"seconds":1,"microseconds":0],"members":[["pid":command.pid,"seconds":1,"microseconds":0]]]]).write(to:job.appendingPathComponent("children.json"))
        try RequestWorkerProcess.reconcileOrphan(in:job,groups:.init(identity:{probe.identity($0)},signal:{probe.signal($0,$1)},group:{probe.group($0)},now:{probe.now},wait:{probe.wait($0)}))
        XCTAssertEqual(probe.signalled,[worker.pid,command.pid])
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("children.json").path))
    }

    func testCleanupPrelaunchEvidenceErrorEntersDurableRecovery() async throws {
        let (root, script) = try recoveryFixture(), initial = try await recoveryService(root,script:script)
        let request = ShaderRequest(prompt:"Cleanup evidence",context:try context())
        _ = try await initial.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        try await initial.cancelQueued(request.id)
        let journal = root.appendingPathComponent("journal.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:journal)) as? [[String:Any]])
        records[0]["cleanupPending"] = true
        try JSONSerialization.data(withJSONObject:records).write(to:journal)
        let gate = CleanupEvidenceProbe(), job = root.appendingPathComponent(request.id.uuidString)
        let service = ShaderRequestService(catalog:DirectoryCatalog(directory:root.appendingPathComponent("catalog")),directory:root,workerScript:script,reconcileWorker:{ folder in
            if folder == job { try await gate.reconcile() }
            try RequestWorkerProcess.reconcileOrphan(in:folder)
        })
        await service.suspend();try await service.initialize(configuration:.init(repository:root.path,enabled:true));await service.resume()
        try await waitFor { await service.recoveryStatuses().contains{$0.kind == .reconciliation && $0.requestID == request.id} }
        try await waitFor {
            let saved = try? JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
            return saved?.entries[RequestPaths.canonical(job)]?.disposition == .cleanup
        }
        let store = try JSONDecoder().decode(RequestRecoveryStore.self,from:Data(contentsOf:root.appendingPathComponent("recovery.json")))
        XCTAssertEqual(store.entries[RequestPaths.canonical(job)]?.disposition,.cleanup)
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("cleanup-started").path))
    }

    func testDetachDuringAutomaticRetryPreventsSecondLaunch() async throws {
        let (root, script) = try recoveryFixture(), gate = RequestPreparationGate()
        try injectSupervisionFaults(script,mode:"run",count:1)
        let service = ShaderRequestService(catalog:DirectoryCatalog(directory:root.appendingPathComponent("catalog")),directory:root,workerScript:script,reconcileWorker:{ journal in
            if (try RequestWorkerOperation.read(in:journal))?.phase == .retryPending { await gate.hold() }
            try RequestWorkerProcess.reconcileOrphan(in:journal)
        })
        await service.suspend();try await service.start(configuration:.init(repository:root.path,enabled:true))
        let request = ShaderRequest(prompt:"Retain on detach",context:try context())
        _ = try await service.control(operation:"requestSubmit",payload:.init(request:request),deviceID:"TV")
        let job = root.appendingPathComponent(request.id.uuidString), patch = job.appendingPathComponent("changes.patch"), bytes = Data([0,255,13,10])
        try bytes.write(to:patch);await service.resume();try await waitFor { await gate.entered }
        let detach = Task { try await service.detachCheckout(.request(request.id)) }
        try await waitFor { await service.recoveryStatuses().contains{$0.disposition == .detach} }
        await gate.release();try await detach.value
        XCTAssertEqual(try String(contentsOf:job.appendingPathComponent("supervision-launches"),encoding:.utf8),"1")
        XCTAssertEqual(try Data(contentsOf:patch),bytes)
    }

    func testNativeBootIdentityCacheRetriesFailureAndKeepsSuccess() {
        let probe = BootIdentityProbe(), cache = RequestBootIdentityCache(read:{probe.read()})
        XCTAssertNil(cache.value());XCTAssertEqual(cache.value(),probe.boot);XCTAssertEqual(cache.value(),probe.boot)
        XCTAssertEqual(probe.calls,2)
    }

    func testHealthyWorkerDoesNotQueueIdleSignalPasses() async throws {
        let (root, script) = try recoveryFixture(), signals = EmptyObservationProbe(), observations = EmptyObservationProbe()
        let worker = RequestWorkerProcess(script:script)
        worker.beforeSignalPass = { signals.observe() }
        worker.afterObservationCommit = { _ in observations.observe() }
        let consuming = Task { do { for try await _ in worker.run(mode:"run",configuration:.init(repository:root.path),directory:root.appendingPathComponent("job")) {} } catch {} }
        defer { worker.stop();consuming.cancel() }
        try await waitFor { observations.count >= 3 }
        XCTAssertEqual(signals.count,0)
        worker.stop();await consuming.value;try await worker.waitForExit()
        XCTAssertGreaterThanOrEqual(signals.count,1)
    }

    func testLegacyOrphanArgumentsUseInjectedProcessOperations() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("legacy-injected")
        try FileManager.default.createDirectory(at:job,withIntermediateDirectories:true)
        let identity = try JSONDecoder().decode(RequestProcessIdentity.self,from:Data("{\"pid\":2147483646,\"seconds\":1,\"microseconds\":0}".utf8))
        let probe = InjectedOwnershipProbe([identity])
        try JSONSerialization.data(withJSONObject:["pid":identity.pid,"script":"fixture.py","directory":job.path]).write(to:job.appendingPathComponent("process.json"))
        try RequestWorkerProcess.reconcileOrphan(in:job,groups:.init(identity:{probe.identity($0)},signal:{probe.signal($0,$1)},group:{probe.group($0)},now:{probe.now},wait:{probe.wait($0)},arguments:{_ in ["fixture.py",job.path]}))
        XCTAssertEqual(probe.signalled,[identity.pid])
        XCTAssertFalse(FileManager.default.fileExists(atPath:job.appendingPathComponent("process.json").path))
    }
    func testOperationBindingReplaysEveryDurableInterruptionWithoutNewAllowance() throws {
        for reset in [false, true] {
            for cut in 1...3 {
                let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("binding")
                let configuration = ShaderRequestConfiguration(repository: root.path)
                var prior = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: job)
                prior.phase = reset ? .paused : .complete; try prior.save(in: job)
                var writes = 0
                let writer: RequestWorkerOperation.Writer = { data, file in
                    try RequestJournalWriter.write(data, to: file); writes += 1
                    if writes == cut { throw CancellationError() }
                }
                XCTAssertThrowsError(try {
                    if reset { try RequestWorkerOperation.restartPaused(in: job, configuration: configuration, writer: writer) }
                    else { _ = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: job, writer: writer) }
                }())
                let interrupted = try XCTUnwrap(RequestWorkerOperation.read(in: job))
                XCTAssertNotEqual(interrupted.id, prior.id)
                let resumed = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: job)
                XCTAssertEqual(resumed.id, interrupted.id); XCTAssertEqual(resumed.phase, .initial)
                XCTAssertNil(resumed.binding)
                try RequestWorkerOperation.validateLaunch(id: resumed.id, configuration: configuration, in: job)
            }
        }
    }

    func testOperationBindingRejectsUnrecordedConfigurationAndCheckout() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("binding")
        let configuration = ShaderRequestConfiguration(repository: root.path)
        var prior = try RequestWorkerOperation.begin(mode: "publication", configuration: configuration, in: job)
        prior.phase = .complete; try prior.save(in: job)
        var writes = 0
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode: "publication", configuration: configuration, in: job, writer: { data, file in
            try RequestJournalWriter.write(data, to: file); writes += 1
            if writes == 1 { throw POSIXError(.ENOSPC) }
        }))
        var modified = configuration; modified.git = "/unexpected/git"
        try RequestWorkerOperation.encodedConfiguration(modified, id: prior.id).write(to: job.appendingPathComponent("configuration.json"))
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode: "publication", configuration: configuration, in: job))
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode: "publication", configuration: .init(repository: root.appendingPathComponent("other").path), in: job))
        XCTAssertNotNil(try RequestWorkerOperation.read(in: job)?.binding)
    }

    func testLegacyUnexplainedBindingRequiresExplicitRecovery() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("legacy-binding")
        let configuration = ShaderRequestConfiguration(repository: root.path)
        let prior = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: job)
        let legacy: [String: Any] = ["formatVersion": 1, "id": UUID().uuidString, "mode": "preflight", "phase": "initial"]
        try JSONSerialization.data(withJSONObject: legacy).write(to: job.appendingPathComponent(RequestWorkerOperation.filename))
        XCTAssertThrowsError(try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: job))
        XCTAssertThrowsError(try RequestWorkerOperation.restartPaused(in: job, configuration: configuration))
        try RequestWorkerOperation.restartPaused(in: job, configuration: configuration, repairLegacyMismatch: true)
        let restored = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: job)
        XCTAssertNotEqual(restored.id, prior.id); XCTAssertEqual(restored.formatVersion, 2)
        try RequestWorkerOperation.validateLaunch(id: restored.id, configuration: configuration, in: job)
    }

    func testOrdinaryFailureAfterRetryClosesOperationForNextVerify() async throws {
        let (root, script) = try recoveryFixture()
        let source = try String(contentsOf: script, encoding: .utf8)
        let prefix = """
        import json,sys
        from pathlib import Path
        job=Path(sys.argv[3]); counter=job/'attempts'
        n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
        if n<=2:
            print(json.dumps(dict(event='failure',failureKind='supervision' if n==1 else 'operational',retryable=n==1,recoveryRequired=False,message='internal fault' if n==1 else 'dirty checkout')),flush=True)
            raise SystemExit(1)
        """
        try (prefix + "\n" + source).write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script, enabled: false); await service.resume()
        do { try await service.verify(configuration: .init(repository: root.path)); XCTFail("Ordinary failure succeeded") }
        catch { XCTAssertTrue(error.localizedDescription.contains("dirty checkout")) }
        XCTAssertEqual(try RequestWorkerOperation.read(in: root.appendingPathComponent("setup"))?.phase, .complete)
        try await service.verify(configuration: .init(repository: root.path))
    }

    func testDetachmentArchivesBindingsAndDanglingMarkersResumably() throws {
        let (root, _) = try recoveryFixture(), job = root.appendingPathComponent("archive")
        _ = try RequestWorkerOperation.begin(mode: "publication", configuration: .init(repository: root.path), in: job)
        let marker = job.appendingPathComponent("supervision.json")
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: root.appendingPathComponent("missing"))
        let id = UUID(), archive = job.appendingPathComponent("detached-" + id.uuidString)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: job.appendingPathComponent(RequestWorkerOperation.filename), to: archive.appendingPathComponent(RequestWorkerOperation.filename))
        try RequestJournalWriter.archive(in: job, id: id)
        try RequestJournalWriter.archive(in: job, id: id)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(marker))
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(archive.appendingPathComponent("supervision.json")))
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(archive.appendingPathComponent("configuration.json")))
        _ = try RequestWorkerOperation.begin(mode: "publication", configuration: .init(repository: root.path), in: job)
    }

    func testDetachPausedPublicationThenVerifyAllowsFreshRebuild() async throws {
        let f = try await publicationRecoveryFixture()
        try injectSupervisionFaults(f.script, mode: "publication", count: 2)
        await f.service.resume()
        do { try await f.service.ensurePublication(force: true); XCTFail("Fault succeeded") } catch {}
        let entries = await f.service.recoveryStatuses(); let entry = try XCTUnwrap(entries.first)
        try await f.service.detachCheckout(.recovery(entry.id))
        var events = await f.service.publicationUpdates().makeAsyncIterator()
        let detached = await events.next()
        XCTAssertNil(detached?.unresolvedFailure)
        try "0".write(to: f.root.appendingPathComponent("supervision-fault-limit"), atomically: true, encoding: .utf8)
        try await f.service.verify(configuration: .init(repository: f.authoring.path))
        try await f.service.ensurePublication(force: true)
        XCTAssertEqual(try RequestWorkerOperation.read(in: f.root.appendingPathComponent("publication"))?.phase, .complete)
    }
    func testRecoveryRepairsHealthyJournalEvenWhenAnotherIsCorrupt() async throws {
        let (root, script) = try recoveryFixture(), configuration = ShaderRequestConfiguration(repository: root.path)
        _ = try initializeRecoveryGit(root)
        let good = root.appendingPathComponent("publication"), bad = root.appendingPathComponent("setup")
        var operation = try RequestWorkerOperation.begin(mode: "publication", configuration: configuration, in: good)
        operation.phase = .paused; try operation.save(in: good)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: bad.appendingPathComponent(RequestWorkerOperation.filename))
        var store = RequestRecoveryStore()
        for journal in [good, bad] {
            let key = RequestPaths.canonical(journal)
            store.entries[key] = .init(journal: key, requestID: nil, configuration: configuration, disposition: .resume, message: "Original supervision failure")
        }
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = try await recoveryService(root, script: script, enabled: false)
        do { try await service.retryReconciliation(); XCTFail("Corrupt journal was ignored") }
        catch { XCTAssertTrue(error.localizedDescription.contains("setup")) }
        let repaired = try XCTUnwrap(RequestWorkerOperation.read(in: good))
        XCTAssertNotEqual(repaired.id, operation.id)
        try RequestWorkerOperation.validateLaunch(id: repaired.id, configuration: configuration, in: good)
        do { try await service.retryReconciliation(); XCTFail("Corruption disappeared") } catch {}
        XCTAssertEqual(try RequestWorkerOperation.read(in: good)?.id, repaired.id)
        let retained = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertNil(retained.entries[RequestPaths.canonical(good)])
        XCTAssertEqual(retained.entries.count, 1)
        XCTAssertTrue(retained.entries[RequestPaths.canonical(bad)]?.message.contains("Original supervision failure") == true)
    }

    func testExplicitRecoveryCompletesSavedCleanupConfigurationIntent() async throws {
        for phase in [RequestWorkerOperation.Phase.initial, .paused] {
            let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root)
            let initial = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Recover corrected paths", context: try context())
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await initial.cancelQueued(request.id)
            let job = root.appendingPathComponent(request.id.uuidString), key = RequestPaths.canonical(job)
            try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": key]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
            var recordData = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
            recordData[0]["cleanupPending"] = true; recordData[0]["cleanupFailure"] = "Original cleanup failure"
            try JSONSerialization.data(withJSONObject: recordData).write(to: root.appendingPathComponent("journal.json"))
            var previous = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: JSONSerialization.data(withJSONObject: recordData[0]["configuration"]!))
            previous.python = "/unavailable/python"; previous.git = "/unavailable/git"
            recordData[0]["configuration"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previous))
            try JSONSerialization.data(withJSONObject: recordData).write(to: root.appendingPathComponent("journal.json"))
            try JSONEncoder().encode(previous).write(to: root.appendingPathComponent("preferences.json"))
            var corrected = previous; corrected.python = "/usr/bin/python3"; corrected.git = "/usr/bin/git"
            var operation = try RequestWorkerOperation.begin(mode: "discard", configuration: previous, in: job)
            operation.phase = phase; try operation.save(in: job)
            var store = RequestRecoveryStore()
            var entry = RequestRecoveryStore.Entry(journal: key, requestID: request.id, configuration: previous, disposition: .cleanup, message: "Original cleanup failure")
            entry.configurationRepair = .init(previous: previous, corrected: corrected, requestIDs: [request.id], updatePreferences: true)
            store.entries[key] = entry
            try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
            let resumed = try await recoveryService(root, script: script)
            try await resumed.retryReconciliation()
            let repairedRecords = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
            let saved = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: JSONSerialization.data(withJSONObject: repairedRecords[0]["configuration"]!))
            XCTAssertEqual(saved.python, corrected.python); XCTAssertEqual(saved.git, corrected.git)
            try RequestWorkerOperation.validateLaunch(id: try XCTUnwrap(RequestWorkerOperation.read(in: job)?.id), configuration: corrected, in: job)
            let finalStore = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
            XCTAssertTrue(finalStore.entries.isEmpty)
        }
    }
    func testLegacyPendingDetachAcquiresDurableArchiveIntentBeforeRetirement() async throws {
        let (root, script) = try recoveryFixture(), journal = root.appendingPathComponent("publication")
        let configuration = ShaderRequestConfiguration(repository: root.path)
        var operation = try RequestWorkerOperation.begin(mode: "publication", configuration: configuration, in: journal)
        operation.phase = .paused; try operation.save(in: journal)
        var store = RequestRecoveryStore()
        let key = RequestPaths.canonical(journal)
        store.entries[key] = .init(journal: key, requestID: nil, configuration: configuration, disposition: .detach, message: "Legacy pending detach")
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = try await recoveryService(root, script: script, enabled: false)
        try await service.retryReconciliation()
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(journal.appendingPathComponent("configuration.json")))
        let archives = try FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("detached-") }
        XCTAssertEqual(archives.count, 1)
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(archives[0].appendingPathComponent(RequestWorkerOperation.filename)))
    }

    private func injectCompletionThenFault(_ script: URL, mode: String, preparation: Bool = false) throws {
        let source = try String(contentsOf: script, encoding: .utf8)
        let prefix = """
        import json,sys
        from pathlib import Path
        mode=sys.argv[1];job=Path(sys.argv[3])
        def emit(event,**data):print(json.dumps(dict(event=event,**data)),flush=True)
        if mode==\(String(reflecting:mode)):
            counter=job/'isolated-attempts';n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
            if \(preparation ? "True" : "False"):
                emit('preparePublication',requiredPreviewShaderIDs=[])
                assert json.loads(sys.stdin.readline())['ok']
            if n==1:
                if mode=='preflight':emit('preflight',checkoutID='first-attempt-only')
                if mode=='publication':emit('publicationReady')
                if mode=='discard':emit('discarded')
                if mode=='run':emit('clarification',question='First attempt only',options=['A','B'])
                emit('failure',failureKind='supervision',retryable=True,recoveryRequired=False,message='Fault after completion')
                raise SystemExit(1)
            raise SystemExit(0)
        """
        try (prefix + "\n" + source).write(to: script, atomically: true, encoding: .utf8)
    }

    func testEveryRetryRequiresItsOwnCompletionEvent() async throws {
        do {
            let (root, script) = try recoveryFixture(); try injectCompletionThenFault(script, mode: "preflight")
            let service = try await recoveryService(root, script: script, enabled: false); await service.resume()
            do { try await service.verify(configuration: .init(repository: root.path)); XCTFail("Stale preflight was accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("completion event")) }
            let accepted = await service.configurationValue(); XCTAssertFalse(accepted.enabled); XCTAssertNil(accepted.checkoutID)
        }
        do {
            let f = try await publicationRecoveryFixture(); try injectCompletionThenFault(f.script, mode: "publication", preparation: true)
            await f.service.resume()
            do { try await f.service.ensurePublication(force: true); XCTFail("Stale publication confirmation was accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("completion event")) }
            let publication = await f.service.publicationStatus(); XCTAssertNil(publication)
        }
        do {
            let (root, script) = try recoveryFixture(); try injectCompletionThenFault(script, mode: "discard")
            let initial = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Cleanup confirmation", context: try context())
            _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            try await initial.cancelQueued(request.id)
            var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
            records[0]["cleanupPending"] = true
            try JSONSerialization.data(withJSONObject: records).write(to: root.appendingPathComponent("journal.json"))
            let service = try await recoveryService(root, script: script); await service.resume()
            try await waitFor { await service.allJobs().first?.message.contains("completion event") == true }
            let pending = await service.hasPendingCleanup(); XCTAssertTrue(pending)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(request.id.uuidString + "/isolated-attempts"), encoding: .utf8), "2")
        }
        do {
            let (root, script) = try recoveryFixture(); try injectCompletionThenFault(script, mode: "run")
            let service = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Result confirmation", context: try context())
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            await service.resume()
            try await waitFor { await service.allJobs().first?.stage == .failed }
            let status = await service.allJobs().first; XCTAssertTrue(status?.message.contains("completion event") == true)
            await service.suspend()
        }
    }

    func testInterpreterExitBeforeEachLaunchGateStageHasTerminalDiagnostic() async throws {
        for stage in ["birth", "identity", "gate"] {
            let (root, script) = try recoveryFixture(), marker = root.appendingPathComponent("executed")
            try "from pathlib import Path;Path(\(String(reflecting:marker.path))).touch()".write(to: script, atomically: true, encoding: .utf8)
            let worker = RequestWorkerProcess(script: script)
            let crash = { kill(worker.process.processIdentifier, SIGKILL); worker.process.waitUntilExit() }
            switch stage {
            case "birth": worker.beforeBirthCapture = crash
            case "identity": worker.beforeIdentityWrite = crash
            default: worker.beforeGateRelease = crash
            }
            do {
                for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {}
                XCTFail("Crashed interpreter succeeded")
            } catch {
                XCTAssertTrue(error is ShaderRequestError, "\(stage): \(error)")
                XCTAssertTrue(error.localizedDescription.contains("signal 9")); XCTAssertTrue(error.localizedDescription.contains("worker-stderr.log"))
            }
            try await worker.waitForExit(); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testDeterministicInterpreterLaunchFailureDoesNotRetryOrPause() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script, enabled: false)
        await service.resume()
        var configuration = ShaderRequestConfiguration(repository: root.path); configuration.python = root.appendingPathComponent("missing-python").path
        do { try await service.verify(configuration: configuration); XCTFail("Missing interpreter succeeded") }
        catch { XCTAssertTrue(error.localizedDescription.contains("could not launch")) }
        let operation = try XCTUnwrap(RequestWorkerOperation.read(in: root.appendingPathComponent("setup")))
        XCTAssertEqual(operation.phase, .complete)
        let recovery = await service.recoveryStatuses(); XCTAssertTrue(recovery.isEmpty)
    }

    func testCancellationDuringRetryPreparationKeepsOriginalFailure() async throws {
        let (root, script) = try recoveryFixture(), gate = RequestPreparationGate()
        try injectSupervisionFaults(script, mode: "preflight", count: 1)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, reconcileWorker: { journal in
                if try RequestWorkerOperation.read(in: journal)?.phase == .retryPending { await gate.hold() }
                try RequestWorkerProcess.reconcileOrphan(in: journal)
            })
        try await service.initialize(configuration: .init(repository: root.path))
        let verifying = Task { try await service.verify(configuration: .init(repository: root.path)) }
        try await waitFor { await gate.entered }; verifying.cancel(); await gate.release()
        do { try await verifying.value; XCTFail("Cancelled Verify succeeded") } catch is CancellationError {}
        let recoveries = await service.recoveryStatuses()
        XCTAssertTrue(recoveries.contains { $0.message.contains("Injected supervision fault") })
        XCTAssertFalse(recoveries.contains { $0.message.contains("CancellationError") })
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("setup/supervision-launches"), encoding: .utf8), "1")
    }
    func testConfirmedCommitIsDeliveredOnceAcrossSupervisionRetry() async throws {
        let f = try await publicationRecoveryFixture()
        let source = try String(contentsOf: f.script, encoding: .utf8), commit = String(repeating: "a", count: 40)
        let prefix = """
        import json,sys
        from pathlib import Path
        job=Path(sys.argv[3])
        def emit(event,**data):print(json.dumps(dict(event=event,**data)),flush=True)
        if sys.argv[1]=='run':
            counter=job/'commit-attempts';n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
            if n==1:
                emit('preparePublication',requiredPreviewShaderIDs=[])
                assert json.loads(sys.stdin.readline())['ok']
            emit('result',result=dict(outputKind='edited',shaderID='plasma',changed=False,summary='Confirmed',approximations=[],commitSHA='\(commit)'))
            if n==1:
                emit('failure',failureKind='supervision',retryable=True,recoveryRequired=False,message='Fault after confirmed commit')
                raise SystemExit(1)
            raise SystemExit(0)
        """
        try (prefix + "\n" + source).write(to: f.script, atomically: true, encoding: .utf8)
        let request = ShaderRequest(prompt: "Deliver once", context: try context())
        _ = try await f.service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await f.service.activateScheduling(); await f.service.resume()
        let job = f.root.appendingPathComponent(request.id.uuidString)
        try await waitFor { (try? RequestWorkerOperation.read(in: job)?.phase) == .complete }
        let status = await f.service.allJobs().first, publication = await f.service.publicationStatus()
        XCTAssertEqual(status?.stage, .awaitingActivation); XCTAssertEqual(status?.result?.commitSHA, commit)
        XCTAssertEqual(publication?.sequence, 1)
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("commit-attempts"), encoding: .utf8), "2")
    }
    func testJournalRetryAvoidsFullScanButExplicitRecoveryChecksOtherJournals() async throws {
        let recorder = JournalVisitRecorder()
        let f = try await publicationRecoveryFixture(reconcile: { journal in
            await recorder.record(journal); try RequestWorkerProcess.reconcileOrphan(in: journal)
        })
        try injectSupervisionFaults(f.script, mode: "publication", count: 1)
        await f.service.resume(); try await f.service.ensurePublication(force: true)
        let setup = f.root.appendingPathComponent("setup"), publication = f.root.appendingPathComponent("publication")
        let setupVisits = await recorder.count(setup), publicationVisits = await recorder.count(publication)
        XCTAssertEqual(setupVisits, 1); XCTAssertEqual(publicationVisits, 3)
        try await f.service.ensurePublication(force: true)
        let laterSetupVisits = await recorder.count(setup), laterPublicationVisits = await recorder.count(publication)
        XCTAssertEqual(laterSetupVisits, 1); XCTAssertEqual(laterPublicationVisits, 4)
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: setup.appendingPathComponent("children.json"))
        do { try await f.service.retryReconciliation(); XCTFail("Unrelated dirty journal was skipped") } catch {}
        let entries = await f.service.recoveryStatuses()
        XCTAssertTrue(entries.contains { $0.journal.map { RequestPaths.canonical($0) } == RequestPaths.canonical(setup) })
        let finalVisits = await recorder.count(setup); XCTAssertGreaterThan(finalVisits, laterSetupVisits)
    }

    func testDanglingProcessEvidenceBlocksDeletionAndExplicitDetachArchivesIt() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Keep marker evidence", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await service.cancelQueued(request.id)
        let job = root.appendingPathComponent(request.id.uuidString), marker = job.appendingPathComponent("supervision.json"), work = job.appendingPathComponent("retained")
        try Data([0, 255, 13, 10]).write(to: work)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: root.appendingPathComponent("missing"))
        do { try await service.deleteFinished(request.id); XCTFail("Deleted dangling evidence") } catch {}
        XCTAssertEqual(try Data(contentsOf: work), Data([0, 255, 13, 10]))
        try await service.detachCheckout(.request(request.id))
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(marker))
        XCTAssertEqual(try Data(contentsOf: work), Data([0, 255, 13, 10]))
        let archives = try FileManager.default.contentsOfDirectory(at: job, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("detached-") }
        XCTAssertEqual(archives.count, 1)
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(archives[0].appendingPathComponent("supervision.json")))
        try await service.retryReconciliation()
        let recoveries = await service.recoveryStatuses(); XCTAssertTrue(recoveries.isEmpty)
    }
    func testMaintenanceRecoveryDoesNotResetRetryForReplacedCheckoutIdentity() async throws {
        let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root)
        var configuration = ShaderRequestConfiguration(repository: root.path); configuration.checkoutID = "original-checkout"
        try Data("replacement-checkout".utf8).write(to: gitdir.appendingPathComponent("holodeck-checkout-id"))
        let journal = root.appendingPathComponent("publication"), key = RequestPaths.canonical(journal)
        var operation = try RequestWorkerOperation.begin(mode: "publication", configuration: configuration, in: journal)
        operation.phase = .paused; try operation.save(in: journal)
        var store = RequestRecoveryStore()
        store.entries[key] = .init(journal: key, requestID: nil, configuration: configuration, disposition: .resume, message: "Original failure")
        try JSONEncoder().encode(store).write(to: root.appendingPathComponent("recovery.json"))
        let service = try await recoveryService(root, script: script, enabled: false)
        do { try await service.retryReconciliation(); XCTFail("Replaced checkout replenished the retry") } catch {}
        XCTAssertEqual(try RequestWorkerOperation.read(in: journal)?.id, operation.id)
        XCTAssertEqual(try RequestWorkerOperation.read(in: journal)?.phase, .paused)
    }

    func testCleanupRepairPersistenceFailureLeavesRecordsPreferencesAndBindingUntouched() async throws {
        let (root, script) = try recoveryFixture(), gitdir = try initializeRecoveryGit(root)
        let initial = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Repair write failure", context: try context())
        _ = try await initial.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await initial.cancelQueued(request.id)
        let job = root.appendingPathComponent(request.id.uuidString)
        try JSONSerialization.data(withJSONObject: ["id": request.id.uuidString, "directory": RequestPaths.canonical(job)]).write(to: gitdir.appendingPathComponent("holodeck-request-owner.json"))
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
        records[0]["cleanupPending"] = true; records[0]["cleanupFailure"] = "Original cleanup failure"
        try JSONSerialization.data(withJSONObject: records).write(to: root.appendingPathComponent("journal.json"))
        let configuration = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: JSONSerialization.data(withJSONObject: records[0]["configuration"]!))
        try JSONEncoder().encode(configuration).write(to: root.appendingPathComponent("preferences.json"))
        var operation = try RequestWorkerOperation.begin(mode: "discard", configuration: configuration, in: job)
        operation.phase = .paused; try operation.save(in: job)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, recoveryWriter: { data, file in
                let store = try JSONDecoder().decode(RequestRecoveryStore.self, from: data)
                if store.entries.values.contains(where: { $0.configurationRepair != nil }) { throw POSIXError(.ENOSPC) }
                try RequestJournalWriter.write(data, to: file)
            })
        await service.suspend(); try await service.initialize(configuration: configuration)
        let recordBytes = try Data(contentsOf: root.appendingPathComponent("journal.json")), preferences = try Data(contentsOf: root.appendingPathComponent("preferences.json"))
        let binding = try Data(contentsOf: job.appendingPathComponent("configuration.json"))
        do { try await service.retryCleanup(request.id, repository: root.path, python: "/corrected/python", git: "/usr/bin/git"); XCTFail("Failed intent write continued") } catch {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("journal.json")), recordBytes)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("preferences.json")), preferences)
        XCTAssertEqual(try Data(contentsOf: job.appendingPathComponent("configuration.json")), binding)
        XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.id, operation.id)
        XCTAssertEqual(try RequestWorkerOperation.read(in: job)?.phase, .paused)
        do { try await service.revoke("unrelated device"); XCTFail("Unrelated persistence bypassed storage recovery") }
        catch { XCTAssertTrue(error is RequestPersistence.Fault) }
        let durable = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertFalse(durable.entries.values.contains { $0.configurationRepair != nil })
    }

    func testVerifyExposesLegacyMismatchRecoveryAndExplicitRecoveryRepairsIt() async throws {
        let (root, script) = try recoveryFixture(); _ = try initializeRecoveryGit(root)
        let configuration = ShaderRequestConfiguration(repository: root.path), journal = root.appendingPathComponent("setup")
        let original = try RequestWorkerOperation.begin(mode: "preflight", configuration: configuration, in: journal)
        let legacy: [String: Any] = ["formatVersion": 1, "id": UUID().uuidString, "mode": "preflight", "phase": "initial"]
        try JSONSerialization.data(withJSONObject: legacy).write(to: journal.appendingPathComponent(RequestWorkerOperation.filename))
        let service = try await recoveryService(root, script: script, enabled: false); await service.resume()
        do { try await service.verify(configuration: configuration); XCTFail("Unexplained binding was accepted") } catch {}
        let entries = await service.recoveryStatuses()
        XCTAssertTrue(entries.contains { $0.journal.map { RequestPaths.canonical($0) } == RequestPaths.canonical(journal) })
        XCTAssertEqual(try RequestWorkerOperation.expectedID(in: journal), original.id)
        try await service.retryReconciliation()
        try await service.verify(configuration: configuration)
        let accepted = await service.configurationValue(); XCTAssertTrue(accepted.enabled)
        let remaining = await service.recoveryStatuses(); XCTAssertTrue(remaining.isEmpty)
    }

    func testUnexpectedSignalAfterLaunchRemainsRetryableSupervision() async throws {
        let (root, script) = try recoveryFixture()
        try "import os,signal;print('{\"event\":\"ready\"}',flush=True);os.kill(os.getpid(),signal.SIGKILL)".write(to: script, atomically: true, encoding: .utf8)
        let worker = RequestWorkerProcess(script: script)
        do {
            for try await _ in worker.run(mode: "run", configuration: .init(repository: root.path), directory: root.appendingPathComponent("job")) {}
            XCTFail("Killed worker succeeded")
        } catch {
            XCTAssertEqual((error as? RequestWorkerSupervisionError)?.retryable, true)
            XCTAssertTrue(error.localizedDescription.contains("signal 9"))
        }
        try await worker.waitForExit()
    }

    func testManualRecoveryDrainsSupersededObserverBeforeStartingAnotherPass() async throws {
        let gate = ReconciliationRetryGate(), recorder = JournalVisitRecorder()
        let f = try await publicationRecoveryFixture(reconcile: { journal in
            await recorder.record(journal); try await gate.reconcile(journal)
        })
        await f.service.resume(); try await waitFor { await gate.entered }
        let retry = Task { try await f.service.retryReconciliation() }
        try await waitFor { !(await f.service.canDisableRequests()) }
        let publication = f.root.appendingPathComponent("publication")
        let beforeDrain = await recorder.count(publication); XCTAssertEqual(beforeDrain, 1)
        await gate.release(); try await retry.value
        let afterDrain = await recorder.count(publication); XCTAssertEqual(afterDrain, 2)
        let statuses = await f.service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
        let allowed = await f.service.canDisableRequests(); XCTAssertTrue(allowed)
    }

    #endif
}

#if os(macOS)
private actor RequestPreparationGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func hold() async {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
#endif

#if os(macOS)
private final class BootIdentityProbe: @unchecked Sendable {
    private let lock = NSLock();private var count = 0
    let boot = UUID().uuidString.lowercased()
    func read() -> String? { lock.withLock { count += 1;return count == 1 ? nil : boot } }
    var calls: Int { lock.withLock{count} }
}
private final class EmptyObservationProbe: @unchecked Sendable {
    private let lock = NSLock();private var value = 0
    func observe() { lock.withLock{value += 1} }
    var count: Int { lock.withLock{value} }
}
private final class InjectedOwnershipProbe: @unchecked Sendable {
    private let lock = NSLock();private var live: [Int32:RequestProcessIdentity];private var clock = 0.0;private var signals: [Int32] = []
    init(_ identities: [RequestProcessIdentity]) { live = Dictionary(uniqueKeysWithValues:identities.map{($0.pid,$0)}) }
    func identity(_ pid: Int32) -> RequestProcessIdentity? { lock.withLock{live[pid]} }
    func group(_ pid: Int32) -> [RequestProcessIdentity] { lock.withLock{live[pid].map{[$0]} ?? []} }
    func signal(_ pid: Int32, _ signal: Int32) -> Int32 { lock.withLock{signals.append(pid);live[pid] = nil};return 0 }
    func wait(_ amount: Double) { lock.withLock{clock += amount} }
    var now: Double { lock.withLock{clock} }
    var signalled: [Int32] { lock.withLock{signals} }
}
private actor CleanupEvidenceProbe {
    private var calls = 0
    func reconcile() throws { calls += 1;if calls == 2 { throw RequestWorkerEvidenceError(cause:"Prelaunch cleanup evidence is invalid") } }
}
private final class SignalRecordingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(Int32,Int32)] = []
    func signal(_ pid: Int32, _ signal: Int32) -> Int32 { lock.withLock { calls.append((pid,signal)) };return kill(pid,signal) }
    func signals(for pid: Int32) -> [Int32] { lock.withLock { calls.filter{$0.0 == pid}.map{$0.1} } }
}
private final class RequestSignalProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var signals = 0
    func signal(_ pid: Int32, _ signal: Int32) -> Int32 { lock.withLock { signals += 1 }; return 0 }
    var signalCount: Int { lock.withLock { signals } }
}
private actor ReconciliationRetryGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func reconcile(_ folder: URL) async throws {
        if !entered {
            entered = true
            await withCheckedContinuation { continuation = $0 }
            throw ShaderRequestError.unavailable("Old failed reconciliation")
        }
    }
    func release() { continuation?.resume(); continuation = nil }
}
#endif

#if os(macOS)
private actor WorkerExitFailureGate {
    func wait(_ worker: RequestWorkerProcess) async throws {
        try await worker.waitForExit()
        throw RequestWorkerTeardownError(cause: "Injected final teardown failure")
    }
}
private actor DetachRecoveryFailureGate {
    func reconcile(_ journal: URL) throws { throw RequestWorkerTeardownError(cause: "Injected live descendants") }
}
#endif

#if os(macOS)
private final class WorkerWaitCounter: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func record() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
#endif

#if os(macOS)
private final class RecoveryWriteProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var first: RequestRecoveryStore.Entry?
    func record(_ data: Data) {
        guard let store = try? JSONDecoder().decode(RequestRecoveryStore.self,from:data),
              let entry = store.entries.values.first(where: { $0.journal.hasSuffix("/selection") }) else { return }
        lock.withLock { if first == nil { first = entry } }
    }
    var firstSelection: RequestRecoveryStore.Entry? { lock.withLock { first } }
}
#endif

#if os(macOS)
private actor JournalVisitRecorder {
    private var visits: [String: Int] = [:]
    func record(_ journal: URL) { visits[RequestPaths.canonical(journal), default: 0] += 1 }
    func count(_ journal: URL) -> Int { visits[RequestPaths.canonical(journal), default: 0] }
}
#endif

#if os(macOS)
private actor DisableEligibilityRecorder {
    private(set) var completedWhileBlocked = false
    private(set) var lastAllowed = false
    func record(_ allowed: Bool, completed: Bool) {
        lastAllowed = allowed
        if completed && !allowed { completedWhileBlocked = true }
    }
}
#endif

#if os(macOS)
private final class NativeObservationProbe: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var remaining: Int, held: Bool, count = 0, clock: TimeInterval = 0
    init(failures: Int = 0, held: Bool = false) { remaining = failures; self.held = held }
    var calls: Int { lock.withLock { count } }
    var entered: Bool { calls > 0 }
    var now: TimeInterval { lock.withLock { clock } }
    func advance(_ duration: TimeInterval) { lock.withLock { clock += duration } }
    func release() { gate.signal() }
    func observe(_ pid: Int32) throws -> [RequestProcessIdentity] {
        let (wait, fail) = lock.withLock { () -> (Bool, Bool) in
            count += 1
            let wait = held; held = false
            let fail = remaining > 0
            if fail { remaining -= 1 }
            return (wait, fail)
        }
        if wait { _ = gate.wait(timeout: .now() + 5) }
        if fail { throw POSIXError(.EIO) }
        return try RequestProcessIdentity.checkedGroup(pid)
    }
}
#endif

#if os(macOS)
private final class WorkerCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var descendants = false
    private var first: Int32?
    func observe(_ values: [RequestProcessIdentity]) { lock.withLock { descendants = descendants || values.count >= 3 } }
    var hasDescendants: Bool { lock.withLock { descendants } }
    var firstPID: Int32? { lock.withLock { first } }
    func signal(_ pid: Int32, _ value: Int32) -> Int32 {
        lock.withLock { if first == nil { first = pid } }
        return kill(pid,value)
    }
}
#endif

#if os(macOS)
private final class PausedIdentityProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed = false, held = false, observed = false
    func armOnce() {
        condition.lock();defer { condition.unlock() }
        if !armed { armed = true;held = true }
    }
    var entered: Bool { condition.lock();defer { condition.unlock() };return observed }
    func release() { condition.lock();held = false;condition.broadcast();condition.unlock() }
    func identity(_ pid: Int32) -> RequestProcessIdentity? {
        condition.lock()
        if held { observed = true }
        while held { condition.wait() }
        condition.unlock()
        return RequestProcessIdentity(pid:pid)
    }
}
#endif

#if os(macOS)
private final class PublishedRepairFailure: @unchecked Sendable {
    private let lock = NSLock(); private var armed = false
    func arm() { lock.withLock { armed = true } }
    func write(_ bytes: Data, _ file: URL) throws {
        try RequestJournalWriter.write(bytes, to: file)
        if lock.withLock({ let value = armed; armed = false; return value }) { throw POSIXError(.EIO) }
    }
}
#endif

#if os(macOS)
private final class PendingDetachWriteProbe: @unchecked Sendable {
    private let lock = NSLock(); private var observed = false; private var lost = false
    var lostIntent: Bool { lock.withLock { lost } }
    func observe(_ bytes: Data, file: URL) {
        guard let store = try? JSONDecoder().decode(RequestRecoveryStore.self, from: bytes) else { return }
        lock.withLock {
            if store.entries.values.contains(where: { $0.disposition == .detach }) { observed = true }
            else if observed {
                let folder = file.deletingLastPathComponent().appendingPathComponent("publication")
                if (try? FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("detached-") }) != true { lost = true }
            }
        }
    }
}
#endif

#if os(macOS)
private final class HeldRecoveryWriter: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var armed = false, waiting = false
    private let empty: Bool
    private let failAfterReplacement: Bool
    private let failureOnRelease: (any Error)?
    init(empty: Bool = false, failAfterReplacement: Bool = false, failureOnRelease: (any Error)? = nil) {
        self.empty = empty; self.failAfterReplacement = failAfterReplacement
        self.failureOnRelease = failureOnRelease
    }
    var entered: Bool { lock.withLock { waiting } }
    func arm() { lock.withLock { armed = true } }
    func release() { gate.signal() }
    func write(_ bytes: Data, _ file: URL) throws {
        let hasEvidence = (try? JSONDecoder().decode(RequestRecoveryStore.self, from: bytes).entries.isEmpty) == false
        let block = lock.withLock { let value = armed && (hasEvidence != empty); if value { armed = false }; return value }
        if block, failAfterReplacement { try RequestJournalWriter.write(bytes, to: file) }
        if block {
            lock.withLock { waiting = true }
            if gate.wait(timeout: .now() + 10) != .success { throw POSIXError(.ETIMEDOUT) }
            if failAfterReplacement { throw POSIXError(.ENOSPC) }
            if let failureOnRelease { throw failureOnRelease }
        }
        try RequestJournalWriter.write(bytes, to: file)
    }
}
#endif

#if os(macOS)
private final class HeldProposalReader: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var calls = 0
    var entered: Bool { count > 0 }
    var count: Int { lock.withLock { calls } }
    func release() { gate.signal() }
    func read(_ journal: URL) throws -> RequestWorkerOperation? {
        let first = lock.withLock { calls += 1; return calls == 1 }
        if first, gate.wait(timeout: .now() + 8) != .success { throw POSIXError(.ETIMEDOUT) }
        return try RequestWorkerOperation.read(in: journal)
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testFailedVerifyPreservesIndependentDetachFinalization() async throws {
        let (root, script) = try recoveryFixture(), original = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Detach before rejected Verify", context: try context())
        _ = try await original.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await original.cancelQueued(request.id)
        let job = root.appendingPathComponent(request.id.uuidString), target = await original.configurationValue()
        var store = RequestRecoveryStore(); store.legacyMigrationComplete = true
        var entry = RequestRecoveryStore.Entry(journal: RequestPaths.canonical(job), requestID: request.id, configuration: target, disposition: .detach, message: "Pending detach")
        entry.archiveID = UUID(); store.entries[entry.journal] = entry
        try store.encoded().write(to: root.appendingPathComponent("recovery.json"))
        try "import json;print(json.dumps(dict(event='failure',message='Ordinary preflight failure')),flush=True);raise SystemExit(1)".write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script); await service.resume()
        do { try await service.verify(configuration: target); XCTFail("Failing preflight succeeded") } catch {}
        let memory = await service.recoveryStatuses()
        let disk = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertTrue(memory.isEmpty); XCTAssertTrue(disk.entries.isEmpty)
        let acknowledgements = try JSONDecoder().decode([DetachedCheckoutAcknowledgement].self, from: Data(contentsOf: root.appendingPathComponent("detached-checkouts.json")))
        XCTAssertEqual(acknowledgements.map(\.requestID), [request.id])
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
        XCTAssertEqual(rows.first?["detached"] as? Bool, true)
    }
    func testRejectedDraftNeverAppearsInObserverStream() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Invisible rejected draft", context: try context()), recorder = DraftObservationRecorder()
        let updates = await service.updates()
        let observer = Task { for await jobs in updates { await recorder.record(jobs) } }
        defer { observer.cancel() }
        let file = root.appendingPathComponent("journal.json")
        try FileManager.default.removeItem(at: file); try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV"); XCTFail("Obstructed proposal succeeded") } catch {}
        // A round trip through the actor ensures its already-enqueued stream values are consumed.
        try await Task.sleep(for: .milliseconds(30))
        let seen = await recorder.ids
        XCTAssertFalse(seen.contains(request.id)); let jobs = await service.allJobs(); XCTAssertTrue(jobs.isEmpty)
    }
    func testSameFolderSelectionSucceedsDuringVerifyWithoutChangingLease() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script, enabled: false)
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3]);(job/'entered').touch()
        while (job/'hold').exists():time.sleep(.005)
        print(json.dumps(dict(event='preflight')),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let setup = root.appendingPathComponent("setup"); try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        try Data().write(to: setup.appendingPathComponent("hold")); await service.resume()
        let config = await service.configurationValue(), verifying = Task { try await service.verify(configuration: config) }
        defer { try? FileManager.default.removeItem(at: setup.appendingPathComponent("hold")); verifying.cancel() }
        try await waitFor { FileManager.default.fileExists(atPath: setup.appendingPathComponent("entered").path) }
        let same = try await service.selectRepository(root); XCTAssertEqual(same, config)
        let cancelled = Task { try await service.disable() }; cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled action succeeded") } catch { XCTAssertTrue(error is CancellationError) }
        try FileManager.default.removeItem(at: setup.appendingPathComponent("hold")); try await verifying.value
        let accepted = await service.configurationValue(); XCTAssertTrue(accepted.enabled)
    }
}
private actor DraftObservationRecorder {
    var ids: Set<UUID> = []
    func record(_ jobs: [ShaderRequestStatus]) { ids.formUnion(jobs.map(\.id)) }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testRejectedAnswerPreservesConcurrentRevocationTransition() async throws {
        let (root, script) = try recoveryFixture(), gate = DraftReplacementGate()
        try "import json; print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)".write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            beforePersistenceReplacement: { try gate.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Revoke while rejecting answer", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.allJobs().first?.stage == .awaitingClarification }
        try await waitFor { !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")) }
        await service.suspend()
        gate.arm(root.appendingPathComponent("journal.json")); defer { gate.release() }
        let pendingQuestion = await service.allJobs().first
        let sequence = try XCTUnwrap(pendingQuestion?.sequence)
        let answer = Task { try await service.control(operation: "requestAnswer", payload: .init(requestID: request.id,
            answer: "Rejected", clarificationSequence: sequence), deviceID: "TV") }
        try await waitFor { gate.entered }
        let revocation = Task { try await service.revoke("TV") }
        await Task.yield()
        let whileCommitting = await service.allJobs().first
        XCTAssertEqual(whileCommitting?.stage, .awaitingClarification)
        gate.release()
        do { _ = try await answer.value; XCTFail("Rejected answer succeeded") } catch {}
        _ = try? await revocation.value
        let before = await service.allJobs().first; XCTAssertEqual(before?.stage, .failed)
        let pending = await service.hasPendingCleanup(); XCTAssertTrue(pending)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("answer.json")))
        try await service.retryReconciliation()
        let after = await service.allJobs().first; XCTAssertEqual(after?.stage, .failed)
        let stillPending = await service.hasPendingCleanup(); XCTAssertTrue(stillPending)
    }
}
private final class DraftReplacementGate: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var target: String?, waiting = false
    private let failureOnRelease: (any Error)?
    init(failAfterRelease: Bool = true, failureOnRelease: any Error = POSIXError(.ENOSPC)) {
        self.failureOnRelease = failAfterRelease ? failureOnRelease : nil
    }
    var entered: Bool { lock.withLock { waiting } }
    func arm(_ url: URL) { lock.withLock { target = url.path; waiting = false } }
    func release() { gate.signal() }
    func before(_ file: URL) throws {
        let pause = lock.withLock { if target == file.path { target = nil; waiting = true; return true }; return false }
        if pause {
            guard gate.wait(timeout: .now() + 8) == .success else { throw POSIXError(.ETIMEDOUT) }
            if let failureOnRelease { throw failureOnRelease }
        }
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testVerifiedRetirementSurvivesValidationBlockerAndRestart() async throws {
        let (root, script) = try recoveryFixture(), fault = RetirementValidationFault()
        try """
        import json,sys
        from pathlib import Path
        patch=Path(sys.argv[3])/'owned-patch'
        if sys.argv[1]=='discard':
            patch.unlink(missing_ok=True)
            print(json.dumps(dict(event='discarded')),flush=True)
        else:
            patch.write_bytes(bytes([0,255,13,10]))
            print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"))
        let service = ShaderRequestService(catalog: catalog, directory: root, workerScript: script,
            waitForWorker: { try await $0.waitForExit(); await fault.fire() })
        await fault.install(service)
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let first = ShaderRequest(prompt: "Completed attempt", context: try context()), second = ShaderRequest(prompt: "Next queued request", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV1")
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "TV2")
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && !$0.isRunning } }
        await service.suspend(); _ = await service.persistenceStatistics()
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
        let restarted = ShaderRequestService(catalog: catalog, directory: root, workerScript: script)
        await restarted.suspend(); try await restarted.start(configuration: .init(repository: root.path, enabled: true))
        try await restarted.retryReconciliation()
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
        let jobs = await restarted.allJobs()
        XCTAssertEqual(jobs.first { $0.id == first.id }?.stage, .awaitingClarification)
        XCTAssertEqual(ShaderRequestScheduling.next(in: jobs), second.id)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(first.id.uuidString).appendingPathComponent("owned-patch")), Data([0,255,13,10]))
        let recovery = await restarted.recoveryStatuses(); XCTAssertTrue(recovery.isEmpty)
    }
    func testStorageRecoveryKeepsInterruptedNormalizationAndDetachedConfiguration() async throws {
        let (root, script) = try recoveryFixture()
        let config = ShaderRequestConfiguration(repository: root.path, enabled: true)
        let request = ShaderRequest(prompt: "Interrupted saved state", context: try context())
        var status = ShaderRequestStatus(request: request, deviceID: "TV"); status.stage = .implementing
        func object<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(request.id.uuidString), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [["status": try object(status), "configuration": try object(config), "revoked": false]]).write(to: root.appendingPathComponent("journal.json"))
        try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"))
        let ack = DetachedCheckoutAcknowledgement(requestID: UUID(), directory: root.appendingPathComponent("old").path, repository: RequestPaths.canonical(root), checkoutID: nil)
        try JSONEncoder().encode([ack]).write(to: root.appendingPathComponent("detached-checkouts.json"))
        try JSONEncoder().encode(config).write(to: root.appendingPathComponent("preferences.json"))
        try JSONEncoder().encode(RequestPersistence.Fault(id: UUID(), generation: 1, operation: "restart fixture", paths: [], primary: "uncertain write")).write(to: root.appendingPathComponent("storage-recovery.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.start(configuration: config)
        try await service.retryReconciliation()
        let jobs = await service.allJobs(), accepted = await service.configurationValue()
        XCTAssertEqual(jobs.first?.stage, .repairing); XCTAssertFalse(accepted.enabled)
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: ShaderRequest(prompt: "Detached", context: context())), deviceID: "TV"); XCTFail("Detached checkout accepted work") } catch {}
    }
    func testFailedRecoveryReloadCannotAuthorizeLaterOrdinaryWrites() async throws {
        let (root, script) = try recoveryFixture(), journal = root.appendingPathComponent("journal.json")
        try Data("[]".utf8).write(to: journal)
        try JSONEncoder().encode(RequestPersistence.Fault(id: UUID(), generation: 1, operation: "restart fixture", paths: [], primary: "uncertain write")).write(to: root.appendingPathComponent("storage-recovery.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let manual = Data("{".utf8); try manual.write(to: journal)
        do { try await service.retryReconciliation(); XCTFail("Malformed restored metadata accepted") } catch {}
        do { try await service.revoke("unrelated"); XCTFail("Ordinary write bypassed recovery") } catch {}
        XCTAssertEqual(try Data(contentsOf: journal), manual)
    }
    func testBackgroundValidationRequiresExplicitRecoveryAndIgnoresDelayedCallback() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        await service.progressPersistenceFailed(RequestPersistence.ValidationError(message: "capacity", operation: "fixture snapshot", revision: 900))
        var statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.contains { $0.kind == .persistence && $0.message.contains("validation") })
        do { try await service.ensurePublication(force: true); XCTFail("Rebuild waited despite validation blocker") } catch {}
        try await service.retryReconciliation()
        await service.progressPersistenceFailed(RequestPersistence.ValidationError(message: "delayed", operation: "fixture snapshot", revision: 901))
        statuses = await service.recoveryStatuses(); XCTAssertFalse(statuses.contains { $0.kind == .persistence })
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("metadata-validation.json")))
    }
    func testValidationDuringImplementationRetainsPatchAndResumesAsRepair() async throws {
        let (root, script) = try recoveryFixture()
        try """
        import json,signal,sys,time
        from pathlib import Path
        signal.signal(signal.SIGTERM,lambda *_:sys.exit(0))
        (Path(sys.argv[3])/'owned-patch').write_bytes(bytes([0,255,13,10]))
        print(json.dumps(dict(event='stage',stage='implementing',message='Working')),flush=True)
        while True:time.sleep(.01)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script), request = ShaderRequest(prompt: "Preserve interrupted implementation", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        let patch = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("owned-patch")
        try await waitFor { RequestProcessIdentity.evidenceExists(patch) }
        await service.progressPersistenceFailed(RequestPersistence.ValidationError(message: "capacity", operation: "fixture snapshot", revision: 900))
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && !$0.isRunning } }
        await service.suspend(); try await service.retryReconciliation()
        let jobs = await service.allJobs()
        XCTAssertEqual(jobs.first?.stage, .repairing)
        XCTAssertEqual(ShaderRequestScheduling.next(in: jobs), request.id)
        XCTAssertEqual(try Data(contentsOf: patch), Data([0,255,13,10]))
    }
    func testBindingMetadataFaultBeforeProcessLaunchRequiresOnlyStorageRecovery() async throws {
        let (root, script) = try recoveryFixture(), fault = BindingMetadataFault()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, beforePersistenceReplacement: { try fault.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Binding metadata failed before launch", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        fault.arm(); await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && !$0.isRunning } }
        await service.suspend()
        let statuses = await service.recoveryStatuses(); XCTAssertFalse(statuses.contains { $0.kind == .reconciliation })
        let jobs = await service.allJobs(); XCTAssertEqual(jobs.first?.stage, .queued)
        let job = root.appendingPathComponent(request.id.uuidString)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("process.json")))
        try await service.retryReconciliation()
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
    }
    func testValidationBetweenDispatchCommitAndLaunchCreatesNoCheckoutRecovery() async throws {
        let (root, script) = try recoveryFixture(), writing = DraftReplacementGate(failAfterRelease: false)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, beforePersistenceReplacement: { try writing.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Never launched", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        writing.arm(root.appendingPathComponent("journal.json")); defer { writing.release() }
        await service.resume(); try await waitFor { writing.entered }
        await service.progressPersistenceFailed(RequestPersistence.ValidationError(message: "capacity", operation: "fixture snapshot", revision: 900))
        writing.release()
        try await waitFor { await service.allJobs().first?.stage == .queued }
        await service.suspend()
        let recovery = await service.recoveryStatuses(); XCTAssertFalse(recovery.contains { $0.kind == .reconciliation })
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("process.json")))
        try await service.retryReconciliation()
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
    }
    func testRestartRecoveryReloadsManuallyRestoredAcceptedMetadata() async throws {
        let (root, script) = try recoveryFixture(), original = try await recoveryService(root, script: script)
        let journal = root.appendingPathComponent("journal.json"), accepted = try Data(contentsOf: journal)
        let request = ShaderRequest(prompt: "Uncertain bytes must not resurrect", context: try context())
        _ = try await original.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let fault = RequestPersistence.Fault(id: UUID(), generation: 17, operation: "uncertain requestSubmit", paths: [journal.path], primary: "Replacement uncertain", expected: [journal.path: CatalogHash.sha256(accepted)])
        try JSONEncoder().encode(fault).write(to: root.appendingPathComponent("storage-recovery.json"))
        let service = try await recoveryService(root, script: script)
        let uncertain = await service.allJobs(); XCTAssertTrue(uncertain.contains { $0.id == request.id })
        try accepted.write(to: journal)
        try await service.retryReconciliation()
        let restored = await service.allJobs(); XCTAssertTrue(restored.isEmpty)
        XCTAssertEqual(try Data(contentsOf: journal), accepted)
        let status = await service.recoveryStatuses(); XCTAssertFalse(status.contains { $0.kind == .persistence })
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testDispatchStorageFailureLeavesRequestEligibleForRecoveryAndLaunch() async throws {
        let (root, script) = try recoveryFixture(), gate = DraftReplacementGate()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            beforePersistenceReplacement: { try gate.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        try await service.retryReconciliation()
        let request = ShaderRequest(prompt: "Dispatch after Storage Recovery", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        gate.arm(root.appendingPathComponent("journal.json")); defer { gate.release() }
        await service.resume(); try await waitFor { gate.entered }
        let staged = await service.allJobs().first; XCTAssertEqual(staged?.stage, .queued)
        gate.release()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence } }
        try await waitFor { !(await service.hasPendingStorageChange) }
        let rejected = await service.allJobs().first; XCTAssertEqual(rejected?.stage, .queued)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("worker-started")))
        try await service.retryReconciliation()
        try await waitFor { RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("worker-started")) }
        await service.suspend()
    }
    func testStaleNormalizationAndDelayedFaultCannotUndoRecovery() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let file = root.appendingPathComponent("journal.json"), backup = root.appendingPathComponent("accepted")
        try FileManager.default.moveItem(at: file, to: backup); try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let request = ShaderRequest(prompt: "Suppress delayed fault", context: try context())
        var fault: RequestPersistence.Fault?
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV") }
        catch { fault = error as? RequestPersistence.Fault }
        XCTAssertNotNil(fault)
        try FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: backup, to: file)
        try await service.retryReconciliation()
        await service.progressPersistenceFailed(try XCTUnwrap(fault))
        let status = await service.recoveryStatuses(); XCTAssertFalse(status.contains { $0.kind == .persistence })
        var stale = RequestRecoveryStore()
        stale.entries[root.path] = .init(journal: root.path, disposition: .resume, message: "Stale entry")
        await service.applyPersistenceReceipt(.init(revision: 999, recovery: [root.appendingPathComponent("recovery.json"): .init(store: stale, generation: 0)]))
        let after = await service.recoveryStatuses(); XCTAssertTrue(after.isEmpty)
    }
    func testEmptyWorkerDiagnosticsDoNotAppendAnOriginalErrorLabel() {
        let cause = RequestWorkerDiagnostic.combined(nil, nil, "", "  ")
        XCTAssertNil(cause)
        XCTAssertFalse(RequestWorkerOwnershipError(cause: cause).localizedDescription.contains("Original error:"))
        XCTAssertFalse(RequestWorkerTeardownError(cause: cause).localizedDescription.contains("Original error:"))
        XCTAssertEqual(RequestWorkerDiagnostic.combined("Primary", nil, "Secondary"), "Primary; Secondary")
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testProposalRevalidatesRecoveryFactsAfterWriterRegistrationWait() async throws {
        let (root, script) = try recoveryFixture(), gate = DraftReplacementGate(failAfterRelease: false)
        try """
        import contextlib,json,os,signal,sys,time
        from pathlib import Path
        with contextlib.suppress(PermissionError):os.setsid()
        job=Path(sys.argv[3])
        def stop(*args):(job/'stopped').touch();sys.exit(130)
        signal.signal(signal.SIGTERM,stop)
        (job/'worker-started').touch()
        while not (job/'progress').exists():time.sleep(.005)
        print(json.dumps(dict(event='stage',stage='implementing',message='Progress before recovery')),flush=True)
        while not (job/'fault').exists():time.sleep(.005)
        print(json.dumps(dict(event='failure',message='New ownership evidence',recoveryRequired=True)),flush=True)
        while True:time.sleep(.005)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            beforePersistenceReplacement: { try gate.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let first = ShaderRequest(prompt: "Active owned work", context: try context()), second = ShaderRequest(prompt: "Revalidate queued proposal", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV1")
        await service.resume()
        let job = root.appendingPathComponent(first.id.uuidString)
        try await waitFor { RequestProcessIdentity.evidenceExists(job.appendingPathComponent("worker-started")) }
        gate.arm(root.appendingPathComponent("journal.json")); defer { gate.release() }
        try Data().write(to: job.appendingPathComponent("progress")); try await waitFor { gate.entered }
        let submission = Task { try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "TV2") }
        try await waitFor { await service.hasPendingStorageChange }
        try Data().write(to: job.appendingPathComponent("fault"))
        try await waitFor { await service.recoveryStatuses().contains { $0.message.contains("New ownership evidence") } }
        gate.release()
        do { _ = try await submission.value; XCTFail("Proposal accepted using stale recovery facts") } catch { XCTAssertTrue(error.localizedDescription.contains("New ownership evidence")) }
        let jobs = await service.allJobs(); XCTAssertFalse(jobs.contains { $0.id == second.id })
        let saved = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: root.appendingPathComponent("recovery.json")))
        XCTAssertTrue(saved.entries.values.contains { $0.message.contains("New ownership evidence") })
        await service.suspend()
        try await waitFor { RequestProcessIdentity.evidenceExists(job.appendingPathComponent("stopped")) }
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testRestartStorageRecoveryPreservesTrustedBundledToolRelocation() async throws {
        let (root, script) = try recoveryFixture(), trusted = "/current/Holodeck.app/Contents/Resources/Tools/holodeck-shader-tool"
        let saved = ShaderRequestConfiguration(repository: root.path, enabled: true)
        try JSONEncoder().encode(saved).write(to: root.appendingPathComponent("preferences.json"))
        let fault = RequestPersistence.Fault(id: UUID(), generation: 9, operation: "restart", paths: [], primary: "Uncertain metadata")
        try JSONEncoder().encode(fault).write(to: root.appendingPathComponent("storage-recovery.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, bundledShaderTool: trusted)
        var incoming = saved; incoming.shaderTool = trusted
        await service.suspend(); try await service.start(configuration: incoming)
        try await service.retryReconciliation()
        let accepted = await service.configurationValue(); XCTAssertEqual(accepted.shaderTool, trusted)
        XCTAssertEqual(accepted.repository, saved.repository)
        let persisted = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: root.appendingPathComponent("preferences.json")))
        XCTAssertEqual(persisted, saved, "Launch relocation must not rewrite manually restored accepted settings")
    }
}
#endif

#if os(macOS)
private final class ReloadCancellationSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    func install(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
    func cancel() { let action = lock.withLock { let value = action; action = nil; return value }; action?() }
}
#endif

#if os(macOS)
private actor RetirementValidationFault {
    private var service: ShaderRequestService?
    func install(_ service: ShaderRequestService) { self.service = service }
    func fire() async {
        let current = service; service = nil
        await current?.progressPersistenceFailed(RequestPersistence.ValidationError(message: "retirement capacity fixture", operation: "fixture snapshot", revision: 900))
    }
}
#endif

#if os(macOS)
private final class BindingMetadataFault: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int?
    func arm() { lock.withLock { remaining = 2 } }
    func before(_ file: URL) throws {
        let fail = lock.withLock {
            guard file.lastPathComponent == "journal.json", let value = remaining else { return false }
            remaining = value > 1 ? value - 1 : nil
            return value == 1
        }
        if fail { throw POSIXError(.ENOSPC) }
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testBindingCommitInterruptionPreventsWorkerLaunch() async throws {
        for detach in [false, true] {
            let (root, script) = try recoveryFixture(), gate = WorkerBindingCommitGate()
            try """
            import sys,time
            from pathlib import Path
            (Path(sys.argv[3])/'worker-started').touch()
            while True:time.sleep(.01)
            """.write(to: script, atomically: true, encoding: .utf8)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
                workerScript: script, beforePersistenceReplacement: { try gate.before($0) })
            await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
            try await service.retryReconciliation()
            let request = ShaderRequest(prompt: "Interrupt the binding commit", context: try context())
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            let job = root.appendingPathComponent(request.id.uuidString), patch = job.appendingPathComponent("owned-patch")
            let bytes = Data([0,255,13,10]); try bytes.write(to: patch)
            gate.arm(); defer { gate.release(); gate.release() }
            await service.resume(); try await waitFor { gate.phase == 2 }
            let interruption = Task {
                if detach { try await service.detachCheckout(.request(request.id)) }
                else { await service.suspend() }
            }
            if detach { try await waitFor { !(await service.configurationValue()).enabled } }
            else { try await waitFor { await service.allJobs().first?.stage == .repairing } }
            gate.release(); try await waitFor { gate.phase == 3 }
            // Keep the interruption's own persistence blocked so its later stop
            // cannot conceal a launch after execution authorization was revoked.
            let marker = job.appendingPathComponent("worker-started")
            try await waitFor {
                let stage = await service.allJobs().first?.stage
                return RequestProcessIdentity.evidenceExists(marker) || stage == .queued
            }
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(marker), "Worker launched after \(detach ? "Detach" : "Suspend")")
            let stage = await service.allJobs().first?.stage; XCTAssertEqual(stage, .queued)
            gate.release(); try await interruption.value
            try await waitFor { !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")) }
            XCTAssertEqual(try Data(contentsOf: patch), bytes)
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(marker))
        }
    }

    func testRestartLaunchEvidenceMatchesCurrentDispatchOperation() async throws {
        for evidence in ["missing-id", "other-id", "matching-id", "process-marker"] {
            let (root, script) = try recoveryFixture(), config = ShaderRequestConfiguration(repository: root.path, enabled: true)
            let seed = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Dispatch after an earlier completed run", context: try context())
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            var originalTimings = await seed.requestTimings(for: request.id).makeAsyncIterator()
            _ = await originalTimings.next()
            let recorder = RequestTimingRecorder(directory: root)
            recorder.record(.dispatched, for: request.id)
            var dispatchedTimings = recorder.updates(for: request.id).makeAsyncIterator()
            _ = await dispatchedTimings.next()
            let job = root.appendingPathComponent(request.id.uuidString)
            var old = try RequestWorkerOperation.begin(mode: "run", configuration: config, in: job)
            old.phase = .complete; try old.save(in: job)
            let file = root.appendingPathComponent("journal.json")
            var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
            var status = try XCTUnwrap(rows[0]["status"] as? [String: Any]); status["stage"] = "implementing"; rows[0]["status"] = status
            let execution = UUID().uuidString
            var dispatch: [String: Any] = ["executionID": execution, "priorStage": "queued", "launched": false, "retirementPending": false]
            if evidence == "other-id" { dispatch["workerOperationID"] = UUID().uuidString }
            if evidence == "matching-id" { dispatch["workerOperationID"] = old.id.uuidString }
            rows[0]["executionID"] = execution; rows[0]["dispatch"] = dispatch
            try JSONSerialization.data(withJSONObject: rows).write(to: file)
            try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"))
            if evidence == "process-marker" { try Data("[]".utf8).write(to: job.appendingPathComponent("children.json")) }
            let restarted = try await recoveryService(root, script: script)
            let stage = await restarted.allJobs().first?.stage
            let expected: ShaderRequestStatus.Stage = evidence == "matching-id" ? .failed : (evidence == "process-marker" ? .repairing : .queued)
            XCTAssertEqual(stage, expected, evidence)

            var recoveredTimings = await restarted.requestTimings(for: request.id).makeAsyncIterator()
            let history = await recoveredTimings.next()
            let attempt = try XCTUnwrap(history?.attempts.first)
            if expected == .failed {
                XCTAssertEqual(attempt.publish.outcome, .failed)
                XCTAssertNotNil(attempt.publish.end)
            } else if expected == .queued {
                XCTAssertEqual(attempt.stages.filter { $0.name == .queue }.count, 2)
                XCTAssertNil(attempt.stages.last?.interval.outcome)
            }
        }
    }

    func testRetryPrelaunchFailurePreservesEarlierVerifiedLaunch() async throws {
        let (root, script) = try recoveryFixture(), interpreter = root.appendingPathComponent("python3"), fault = SettlementValidationFault(at: 2)
        try FileManager.default.createSymbolicLink(at: interpreter, withDestinationURL: URL(fileURLWithPath: "/usr/bin/python3"))
        try """
        import json,sys
        from pathlib import Path
        (Path(sys.argv[3])/'owned-patch').write_bytes(bytes([0,255,13,10]))
        Path(\(String(reflecting: interpreter.path))).unlink()
        print(json.dumps(dict(event='failure',failureKind='supervision',retryable=True,recoveryRequired=False,message='First attempt supervision fault')),flush=True)
        raise SystemExit(1)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            waitForWorker: { try await $0.waitForExit(); await fault.afterWait() })
        await fault.install(service)
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, python: interpreter.path, enabled: true))
        let request = ShaderRequest(prompt: "Keep verified launch history across retries", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && !$0.isRunning } }
        let stage = await service.allJobs().first?.stage; XCTAssertEqual(stage, .repairing)
        let patch = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("owned-patch")
        XCTAssertEqual(try Data(contentsOf: patch), Data([0,255,13,10]))
        await service.suspend()
    }

    func testWorkerStartupFailureTimingStopsBeforeProcessSettlement() async throws {
        let (root, script) = try recoveryFixture(), settlement = RequestPreparationGate()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: script, waitForWorker: { process in
                try await process.waitForExit()
                await settlement.hold()
            })
        addTeardownBlock { await settlement.release(); await service.suspend() }
        await service.suspend()
        try await service.start(configuration: .init(repository: root.path,
            python: root.appendingPathComponent("missing-python").path, enabled: true))
        let request = ShaderRequest(prompt: "Measure launch failure", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()

        try await waitFor { await settlement.entered }
        let beforeSettlement = RequestTimingStamp.now()
        await settlement.release()
        try await waitFor { await service.allJobs().first?.stage == .failed }
        var updates = await service.requestTimings(for: request.id).makeAsyncIterator()
        let timing = await updates.next()
        let startup = try XCTUnwrap(timing?.attempts.first?.stages.first { $0.name == .workerStartup }?.interval)
        XCTAssertEqual(startup.outcome, .failed)
        let end = try XCTUnwrap(startup.end)
        XCTAssertLessThan(end.elapsed, beforeSettlement.elapsed)
    }

    func testFirstPrelaunchFailureDoesNotBecomeVerifiedLaunch() async throws {
        let (root, script) = try recoveryFixture(), fault = SettlementValidationFault(at: 1)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            waitForWorker: { try await $0.waitForExit(); await fault.afterWait() })
        await fault.install(service)
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, python: root.appendingPathComponent("missing-python").path, enabled: true))
        let request = ShaderRequest(prompt: "No launch gate was opened", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && !$0.isRunning } }
        let stage = await service.allJobs().first?.stage; XCTAssertEqual(stage, .queued)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("worker-started")))
        await service.suspend(); try await service.retryReconciliation()
        let recovered = await service.allJobs().first?.stage; XCTAssertEqual(recovered, .queued)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
    }
}

private final class WorkerBindingCommitGate: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var armed = false, journalWrites = 0, currentPhase = 0
    var phase: Int { lock.withLock { currentPhase } }
    func arm() { lock.withLock { armed = true } }
    func release() { gate.signal() }
    func before(_ file: URL) throws {
        let pause = lock.withLock {
            guard armed else { return false }
            if currentPhase == 2 { currentPhase = 3; armed = false; return true }
            guard file.lastPathComponent == "journal.json" else { return false }
            journalWrites += 1
            if journalWrites == 2 { currentPhase = 2; return true }
            return false
        }
        if pause, gate.wait(timeout: .now() + 8) != .success { throw POSIXError(.ETIMEDOUT) }
    }
}

private actor SettlementValidationFault {
    private let target: Int
    private var count = 0
    private var service: ShaderRequestService?
    init(at target: Int) { self.target = target }
    func install(_ service: ShaderRequestService) { self.service = service }
    func afterWait() async {
        count += 1
        if count == target {
            let current = service; service = nil
            await current?.progressPersistenceFailed(RequestPersistence.ValidationError(message: "Metadata unavailable after verified settlement", operation: "fixture snapshot", revision: 900))
        }
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testCleanupMetadataPauseResumesAfterStorageRecovery() async throws {
        let (root, script) = try recoveryFixture(), gate = RequestPreparationGate()
        let seed = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Resume metadata-paused cleanup", context: try context())
        _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await seed.cancelQueued(request.id)
        let file = root.appendingPathComponent("journal.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String:Any]])
        rows[0]["cleanupPending"] = true
        try JSONSerialization.data(withJSONObject: rows).write(to: file)
        let patch = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("owned-patch")
        let bytes = Data([0,255,13,10]); try bytes.write(to: patch)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("cat2")), directory: root,
            workerScript: script, prepareCleanup: { await gate.hold() })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true)); await service.resume()
        try await waitFor { await gate.entered }
        await service.progressPersistenceFailed(RequestPersistence.ValidationError(message: "Cleanup metadata pause", operation: "fixture snapshot", revision: 900))
        await gate.release()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && !$0.isRunning } }
        XCTAssertEqual(try Data(contentsOf: patch), bytes)
        await service.suspend(); try await service.retryReconciliation()
        let recovery = await service.recoveryStatuses()
        XCTAssertFalse(recovery.contains { $0.message.contains("Cleanup metadata pause") })
        await service.resume()
        try await waitFor { !(await service.hasPendingCleanup()) }
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(patch))
        await service.suspend()
    }

    func testFailedRetrySettlementCannotRetireEarlierAttemptProof() async throws {
        let (root, script) = try recoveryFixture(), proof = SettlementEvidenceFixture()
        try """
        import json,signal,sys,time
        from pathlib import Path
        job=Path(sys.argv[3]);counter=job/'count';n=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(n))
        if n==2:
            def stop(*args):
                while not (job/'allow-stop').exists():time.sleep(.005)
                sys.exit(0)
            signal.signal(signal.SIGTERM,stop)
        print(json.dumps(dict(event='failure',failureKind='supervision',retryable=True,recoveryRequired=False,message='Attempt supervision fault')),flush=True)
        if n==2:
            while True:time.sleep(.005)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, waitForWorker: { try await proof.settle($0, failSecond: true) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Do not reuse old settlement proof", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let release = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("allow-stop")
        addTeardownBlock { try? Data().write(to: release); let child = await proof.child; try? await child?.waitForExit() }
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation && !$0.isRunning } }
        let child = await proof.child; XCTAssertTrue(child?.process.isRunning == true)
        XCTAssertTrue(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String:Any]])
        XCTAssertNotNil(rows[0]["dispatch"])
        try Data().write(to: release); try await child?.waitForExit(); await service.suspend()
    }

    func testUnverifiableRetirementMarkerHasVisibleRecoveryAndCanRetry() async throws {
        let (root, script) = try recoveryFixture(), proof = SettlementEvidenceFixture(), active = root.appendingPathComponent("active.json")
        try "import json;print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)".write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, waitForWorker: { try await proof.settle($0, replaceMarker: active) })
        let gitdir = try initializeRecoveryGit(root), checkoutID = UUID().uuidString
        try checkoutID.write(to: gitdir.appendingPathComponent("holodeck-checkout-id"), atomically: true, encoding: .utf8)
        var configuration = ShaderRequestConfiguration(repository: root.path, enabled: true); configuration.checkoutID = checkoutID
        await service.suspend(); try await service.start(configuration: configuration)
        let request = ShaderRequest(prompt: "Report retirement evidence failure", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation && $0.message.contains("active marker") && !$0.isRunning } }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: active.path), "missing-active-target")
        await service.suspend()
        try FileManager.default.removeItem(at: active); try JSONEncoder().encode(request.id).write(to: active)
        try await service.retryReconciliation()
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(active))
        let status = await service.allJobs().first; XCTAssertEqual(status?.stage, .awaitingClarification)
    }

    func testPublicationWaitsForBackgroundRetirementSave() async throws {
        for (failStorage, releaseHost) in [(false, false), (true, false), (false, true)] {
            let (root, script) = try recoveryFixture(), proof = SettlementEvidenceFixture(), active = root.appendingPathComponent("active.json")
            let gate = HeldRecoveryWriter(failureOnRelease: failStorage ? POSIXError(.ENOSPC) : nil)
            try "import json;print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)"
                .write(to: script, atomically: true, encoding: .utf8)
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
                workerScript: script, waitForWorker: { try await proof.settle($0, replaceMarker: active) },
                recoveryWriter: { try gate.write($0, $1) })
            let owner = service.retainOwner()
            addTeardownBlock { gate.release(); owner.release(); await service.suspend() }
            let gitdir = try initializeRecoveryGit(root), checkoutID = UUID().uuidString
            try checkoutID.write(to: gitdir.appendingPathComponent("holodeck-checkout-id"), atomically: true, encoding: .utf8)
            var configuration = ShaderRequestConfiguration(repository: root.path, enabled: true)
            configuration.checkoutID = checkoutID
            await service.suspend()
            try await service.start(configuration: configuration)
            let request = ShaderRequest(prompt: "Wait for retirement save", context: try context())
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            gate.arm()
            await service.resume()
            try await waitFor { gate.entered }

            let publication = Task { try await service.ensurePublication() }
            defer { publication.cancel(); gate.release() }
            try await waitFor { await service.pendingPublicationWaiterCount == 1 }
            var whileSaving = await service.publicationUpdates().makeAsyncIterator()
            let pending = await whileSaving.next()
            XCTAssertNil(pending?.unresolvedFailure)
            if releaseHost {
                owner.release()
                try await waitFor { await service.pendingPublicationWaiterCount == 0 }
                do { try await publication.value; XCTFail("Ownerless publication succeeded") }
                catch { XCTAssertTrue(error.localizedDescription.contains("paused until a local host reconnects"), error.localizedDescription) }
                gate.release()
            } else {
                gate.release()
                let failure = try await recoveryFailure(publication)
                let expected = failStorage ? "Storage recovery required" : "Cannot retire active marker"
                XCTAssertTrue(failure.message.contains(expected), failure.message)
            }
            try await waitFor { await service.recoveryStatuses().contains { $0.kind == .reconciliation && !$0.isRunning &&
                $0.requestID == request.id && $0.message.contains("Cannot retire active marker") } }
            let log = root.appendingPathComponent(request.id.uuidString).appendingPathComponent("recovery-diagnostic.log")
            try await waitFor { (try? String(contentsOf: log, encoding: .utf8).contains("Cannot retire active marker")) == true }
        }
    }
}
private actor SettlementEvidenceFixture {
    private var count = 0
    private(set) var child: RequestWorkerProcess?
    func settle(_ process: RequestWorkerProcess, failSecond: Bool = false, replaceMarker: URL? = nil) async throws {
        count += 1
        if count == 2 && failSecond { child = process; throw RequestWorkerTeardownError(cause: "Injected unverified retry") }
        try await process.waitForExit()
        if let replaceMarker, count == 1 {
            try FileManager.default.removeItem(at: replaceMarker)
            try FileManager.default.createSymbolicLink(atPath: replaceMarker.path, withDestinationPath: "missing-active-target")
        }
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testDelayedWriterValidationRetainsActualOriginAcrossRecovery() async throws {
        let (root, script) = try recoveryFixture(), writer = RequestPersistence(), delivery = ValidationDeliveryGate()
        let service = try await recoveryService(root, script: script)
        await service.progressPersistenceFailed(RequestPersistence.ValidationError(message: "Initial capacity", operation: "fixture snapshot", revision: 900))
        writer.enqueueProgress(.init(revision: 1, files: [.init(url: root.appendingPathComponent("old.json"), encode: { throw RequestPersistence.ValidationError(message: "Old actual snapshot") })]), failed: { error in
            Task { await delivery.deliver(error, to: service) }
        })
        try await waitFor { await delivery.entered }
        try await service.retryReconciliation()
        await delivery.release()
        try await waitFor { await delivery.completed }
        let afterOld = await service.recoveryStatuses(); XCTAssertFalse(afterOld.contains { $0.kind == .persistence })
        writer.enqueueProgress(.init(revision: 10_000, files: [.init(url: root.appendingPathComponent("old.json"), encode: { throw RequestPersistence.ValidationError(message: "New actual snapshot") })]), failed: { error in
            Task { await service.progressPersistenceFailed(error) }
        })
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence && $0.message.contains("New actual snapshot") } }
    }

    func testDeferredSettlementAndFinishApplyAfterCallerCommit() async throws {
        let (root, script) = try recoveryFixture(), settlement = RequestPreparationGate(), commit = DraftReplacementGate(failAfterRelease: false)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            waitForWorker: { try await $0.waitForExit(); await settlement.hold() }, beforePersistenceReplacement: { try commit.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, python: root.appendingPathComponent("missing-python").path, enabled: true))
        let first = ShaderRequest(prompt: "Never opened a gate", context: try context()), second = ShaderRequest(prompt: "Independent caller commit", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: first), deviceID: "TV1")
        let patch = root.appendingPathComponent(first.id.uuidString).appendingPathComponent("owned-patch"), bytes = Data([0,255,13,10]); try bytes.write(to: patch)
        await service.resume(); try await waitFor { await settlement.entered }
        commit.arm(root.appendingPathComponent("journal.json")); defer { commit.release() }
        let submission = Task { try await service.control(operation: "requestSubmit", payload: .init(request: second), deviceID: "TV2") }
        try await waitFor { commit.entered }
        let suspension = Task { await service.suspend() }
        try await waitFor { await service.isSuspended }
        await settlement.release()
        try await waitFor { await service.pendingRecordTransitionCount >= 4 }
        commit.release(); _ = try await submission.value; await suspension.value
        try await waitFor { !RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")) }
        let jobs = await service.allJobs(); XCTAssertEqual(jobs.first { $0.id == first.id }?.stage, .queued)
        XCTAssertTrue(jobs.contains { $0.id == second.id }); XCTAssertEqual(try Data(contentsOf: patch), bytes)
    }
}
private actor ValidationDeliveryGate {
    private(set) var entered = false
    private(set) var completed = false
    private var continuation: CheckedContinuation<Void,Never>?
    func deliver(_ error: Error, to service: ShaderRequestService) async {
        entered = true; await withCheckedContinuation { continuation = $0 }
        await service.progressPersistenceFailed(error); completed = true
    }
    func release() { continuation?.resume(); continuation = nil }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testConcurrentStartupSharesRetirementAndCancelledWaiter() async throws {
        let (root, script) = try recoveryFixture(), gate = StartupInspectionGate()
        let request = ShaderRequest(prompt: "One startup inspection", context: try context()), operation = UUID()
        let config = ShaderRequestConfiguration(repository: root.path, enabled: true)
        let status = ShaderRequestStatus(request: request, deviceID: "TV")
        func object<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
        let row: [String: Any] = ["status": try object(status), "configuration": try object(config), "revoked": false, "executionID": operation.uuidString,
            "dispatch": ["executionID": operation.uuidString, "priorStage": "queued", "launched": false, "retirementPending": false]]
        try JSONSerialization.data(withJSONObject: [row]).write(to: root.appendingPathComponent("journal.json"))
        try JSONEncoder().encode(config).write(to: root.appendingPathComponent("preferences.json"))
        try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root,
            workerScript: script, reconcileWorker: { _ in await gate.inspect() })
        await service.suspend()
        let cancelled = Task { try await service.initialize(configuration: config) }
        try await waitFor { await gate.count == 1 }
        let survivor = Task { try await service.initialize(configuration: config) }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled startup waiter remained blocked") } catch is CancellationError {} catch { XCTFail("Unexpected cancellation: \(error)") }
        var waiters: [Task<Void, Error>] = []
        for _ in 0..<14 { waiters.append(Task { try await service.initialize(configuration: config) }) }
        await gate.release(); try await survivor.value
        for waiter in waiters { try await waiter.value }
        let inspections = await gate.count, loads = await service.acceptedMetadataLoadCount
        XCTAssertEqual(inspections, 1); XCTAssertEqual(loads, 1)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
    }

    func testUnreadableStartupMetadataIsAnActionableBlockerUntilExplicitRepair() async throws {
        for name in ["preferences.json", "active.json", "recovery.json", "dangling-preferences"] {
            let (root, script) = try recoveryFixture()
            let file = root.appendingPathComponent(name == "dangling-preferences" ? "preferences.json" : name)
            let bytes = name == "recovery.json" ? Data("{\"formatVersion\":2,\"entries\":{}}".utf8) : Data("{".utf8)
            if name == "dangling-preferences" { try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "missing-preferences") }
            else { try bytes.write(to: file) }
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
            await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
            let issues = await service.recoveryStatuses(), configuration = await service.configurationValue()
            XCTAssertFalse(configuration.enabled)
            XCTAssertTrue(issues.contains { $0.kind == .persistence && $0.message.contains(file.lastPathComponent) && $0.message.contains("Retry Recovery") }, name)
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("journal.json")), "Invalid startup must not publish partial metadata")
            if name == "dangling-preferences" { XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), "missing-preferences") }
            else { XCTAssertEqual(try Data(contentsOf: file), bytes) }
            do { try await service.retryReconciliation(); XCTFail("Unrepaired metadata was accepted") } catch { XCTAssertTrue(error.localizedDescription.contains(file.lastPathComponent)) }
            try FileManager.default.removeItem(at: file)
            if file.lastPathComponent == "preferences.json" { try JSONEncoder().encode(ShaderRequestConfiguration(repository: root.path, enabled: true)).write(to: file) }
            try await service.retryReconciliation()
            let after = await service.recoveryStatuses(); XCTAssertFalse(after.contains { $0.kind == .persistence })
        }
    }

    func testFastModeIsOptInForPreferencesAndCapturedJobs() throws {
        var config = ShaderRequestConfiguration()
        XCTAssertFalse(config.fastMode)
        config.fastMode = true
        let encoded = try JSONEncoder().encode(config)
        XCTAssertTrue(try ShaderRequestConfiguration.decodePreferences(encoded).fastMode)
        XCTAssertTrue(try JSONDecoder().decode(ShaderRequestConfiguration.self, from: encoded).fastMode)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "fastMode")
        let old = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertFalse(try ShaderRequestConfiguration.decodePreferences(old).fastMode)
        let captured = try JSONDecoder().decode(ShaderRequestConfiguration.self, from: old)
        XCTAssertFalse(captured.fastMode)
        XCTAssertTrue(try RequestWorkerOperation.matches(old, configuration: captured, id: nil))
        XCTAssertFalse(try RequestWorkerOperation.matches(old, configuration: config, id: nil))
    }

    func testLegacyPreferencesDecodeOnceAndUnsupportedShapesStayBlocked() async throws {
        let (root, script) = try recoveryFixture(), file = root.appendingPathComponent("preferences.json")
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ShaderRequestConfiguration(repository: root.path, model: "legacy", enabled: false))) as? [String: Any])
        value.removeValue(forKey: "shaderTool"); value.removeValue(forKey: "reasoning")
        try JSONSerialization.data(withJSONObject: value).write(to: file)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: .init())
        var accepted = await service.configurationValue()
        XCTAssertEqual(accepted.model, "legacy"); XCTAssertEqual(accepted.reasoning, "high")
        let reads = await service.preferencesReadCount; XCTAssertEqual(reads, 1)
        value["model"] = "updated"; try JSONSerialization.data(withJSONObject: value).write(to: file)
        try await service.initialize(configuration: .init()); accepted = await service.configurationValue(); XCTAssertEqual(accepted.model, "legacy")
        let conflicts = await service.recoveryStatuses(); XCTAssertTrue(conflicts.contains { $0.message.contains("conflict") })
        value.removeValue(forKey: "enabled"); try JSONSerialization.data(withJSONObject: value).write(to: file)
        try await service.initialize(configuration: .init())
        let rows = await service.recoveryStatuses(); XCTAssertTrue(rows.contains { $0.kind == .persistence && $0.message.contains("preferences.json") })
    }

    func testRestartPreservesParkedDispatchStatesAndTerminalCleanupPriority() async throws {
        for stage in [ShaderRequestStatus.Stage.awaitingActivation, .awaitingClarification, .failed] {
            let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Parked or terminal cleanup", context: try context()), next = ShaderRequest(prompt: "Queued follower", context: try context())
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV1")
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "TV2")
            let journal = root.appendingPathComponent("journal.json"), operation = UUID()
            var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
            let index = try XCTUnwrap(rows.firstIndex { ($0["status"] as? [String: Any])?["id"] as? String == request.id.uuidString })
            var status = try XCTUnwrap(rows[index]["status"] as? [String: Any]); status["stage"] = stage.rawValue; rows[index]["status"] = status
            rows[index]["executionID"] = operation.uuidString
            rows[index]["dispatch"] = ["executionID": operation.uuidString, "priorStage": "implementing", "launched": true, "retirementPending": false]
            if stage == .failed { rows[index]["cleanupPending"] = true }
            try JSONSerialization.data(withJSONObject: rows).write(to: journal)
            try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"))
            let service = try await recoveryService(root, script: script)
            let jobs = await service.allJobs(); XCTAssertEqual(jobs.first { $0.id == request.id }?.stage, stage)
            if stage == .failed {
                await service.resume()
                try await waitFor { RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("cleanup-started")) }
                await service.suspend()
            }
        }
    }
}
private actor StartupInspectionGate {
    private(set) var count = 0
    private var continuation: CheckedContinuation<Void, Never>?
    func inspect() async { count += 1; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testBlockedStartupCannotReplaceRetainedSharedMetadata() async throws {
        for action in ["verify", "select", "revoke", "detach", "submit"] {
            let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
            let request = ShaderRequest(prompt: "Retained exact metadata", context: try context())
            _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
            var store = RequestRecoveryStore()
            let journal = RequestPaths.canonical(root.appendingPathComponent("setup"))
            store.entries[journal] = .init(journal: journal, requestID: nil, configuration: nil, disposition: .resume, message: "Retain this evidence")
            try store.encoded().write(to: root.appendingPathComponent("recovery.json"))
            let ack = DetachedCheckoutAcknowledgement(requestID: UUID(), directory: root.appendingPathComponent("old").path, repository: root.path + "-detached", checkoutID: nil)
            try JSONEncoder().encode([ack]).write(to: root.appendingPathComponent("detached-checkouts.json"))
            let names = ["journal.json", "recovery.json", "detached-checkouts.json"]
            let retained = try names.map { try Data(contentsOf: root.appendingPathComponent($0)) }
            try Data("{".utf8).write(to: root.appendingPathComponent("preferences.json"))
            let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
            await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
            do {
                switch action {
                case "verify": try await service.verify(configuration: .init(repository: root.path))
                case "select": _ = try await service.selectRepository(root.appendingPathComponent("other"))
                case "revoke": try await service.revoke("TV")
                case "detach": try await service.detachCheckout(.selectedCheckout)
                default: _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
                }
                XCTFail("Blocked startup accepted \(action)")
            } catch {}
            for (name, bytes) in zip(names, retained) { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), bytes, action + ": " + name) }
        }
    }

    func testRepairedDirectoryInspectsRetainedFaultBeforeRecoveryWrites() async throws {
        let (parent, script) = try recoveryFixture(), root = parent.appendingPathComponent("requests")
        try Data("obstruction".utf8).write(to: root)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: parent.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: .init(repository: parent.path, enabled: true))
        try FileManager.default.moveItem(at: root, to: parent.appendingPathComponent("retained-obstruction"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fault = RequestPersistence.Fault(id: UUID(), generation: 91, operation: "retained ownership", paths: [], primary: "Manual proof required", manualRepairRequired: true)
        let bytes = try JSONEncoder().encode(fault), marker = root.appendingPathComponent("storage-recovery.json")
        try bytes.write(to: marker)
        do { try await service.retryReconciliation(); XCTFail("Fault inspection was bypassed") } catch { XCTAssertTrue(error.localizedDescription.contains("Manual proof")) }
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("journal.json")))
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.contains { $0.message.contains("Manual proof") })
    }

    func testStartupRetirementFailureRetainsItsJournalCategory() async throws {
        let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Retirement fault", context: try context())
        _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let journal = root.appendingPathComponent("journal.json"), execution = UUID()
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        rows[0]["executionID"] = execution.uuidString
        rows[0]["dispatch"] = ["executionID": execution.uuidString, "priorStage": "queued", "launched": false, "retirementPending": false]
        try JSONSerialization.data(withJSONObject: rows).write(to: journal)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            reconcileWorker: { _ in throw ShaderRequestError.unavailable("Retirement observation unavailable") })
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        let statuses = await service.recoveryStatuses()
        XCTAssertTrue(statuses.contains { $0.kind == .reconciliation &&  $0.journal.map { RequestPaths.canonical($0) } == RequestPaths.canonical(root.appendingPathComponent(request.id.uuidString)) && $0.message.contains("Retirement observation unavailable") })
        XCTAssertFalse(statuses.contains { $0.message.contains("metadata is unreadable") })
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testBlockedInitializationRestoresFirstInputDisabledUntilVerification() async throws {
        let (root, script) = try recoveryFixture(), active = root.appendingPathComponent("active.json")
        try Data("{".utf8).write(to: active)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        addTeardownBlock { await service.suspend() }
        let input = ShaderRequestConfiguration(repository: root.path, codex: "/captured/codex", python: "/usr/bin/python3", git: "/usr/bin/git", shaderTool: "/captured/tool", model: "captured-model", reasoning: "medium", enabled: true)
        await service.suspend(); try await service.initialize(configuration: input)
        try await service.initialize(configuration: .init())
        let blocked = await service.setupSnapshot(); XCTAssertEqual(blocked.phase, .blockedInitialization); XCTAssertNil(blocked.configuration)
        try FileManager.default.removeItem(at: active)
        try await service.retryReconciliation()
        var expected = input; expected.enabled = false
        let accepted = await service.configurationValue(), snapshot = await service.setupSnapshot()
        XCTAssertEqual(accepted, expected); XCTAssertEqual(snapshot.phase, .requiresVerification)
        XCTAssertEqual(try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: root.appendingPathComponent("preferences.json"))), expected)
        try await service.detachCheckout(.selectedCheckout)
        let disabled = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
        XCTAssertFalse(disabled.enabled)
        XCTAssertEqual(disabled.message, "Settings restored. Verify setup on the Mac to enable requests.")

        try await service.disable()
        let stale = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
        XCTAssertEqual(stale.message, "Shader requests are disabled.")
        let job = root.appendingPathComponent("publication")
        let key = RequestPaths.canonical(job)
        _ = try RequestWorkerOperation.begin(mode: "publication", configuration: expected, in: job)
        let recoveryFile = root.appendingPathComponent("recovery.json")
        var store = try JSONDecoder().decode(RequestRecoveryStore.self, from: Data(contentsOf: recoveryFile))
        let pending = RequestRecoveryStore.Entry(journal: key, configuration: expected, disposition: .detach,
            message: "Pending Detach", archiveID: UUID())
        store.entries[key] = pending
        let generation = await service.recoveryRevision
        await service.applyPersistenceReceipt(.init(revision: 0, recovery: [recoveryFile: .init(store: store, generation: generation)]))

        let workingPreflight = try Data(contentsOf: script)
        try "import json;print(json.dumps(dict(event='failure',message='Test stops before setup acceptance')),flush=True);raise SystemExit(1)"
            .write(to: script, atomically: true, encoding: .utf8)
        await service.resume()
        do { try await service.verify(configuration: expected); XCTFail("Preflight should fail after finishing Detach") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Test stops before setup acceptance"), error.localizedDescription) }
        let remaining = await service.recoveryStatuses()
        XCTAssertFalse(remaining.contains { $0.id == pending.id })
        let reconciled = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV")
        XCTAssertFalse(reconciled.enabled)
        XCTAssertEqual(reconciled.message, disabled.message)

        try workingPreflight.write(to: script, options: .atomic)
        try await service.verify(configuration: expected)
        let verified = await service.setupSnapshot(); XCTAssertEqual(verified.phase, .accepted); XCTAssertTrue(verified.configuration?.enabled == true)
    }

    func testSelectionBeforeFirstInitializeUsesCurrentAcceptedConfiguration() async throws {
        let (root, script) = try recoveryFixture()
        let first = ShaderRequestConfiguration(repository: root.path, model: "saved-model", enabled: false)
        try JSONEncoder().encode(first).write(to: root.appendingPathComponent("preferences.json"))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend()
        let selected = try await service.selectRepository(root.appendingPathComponent("B"))
        try await service.initialize(configuration: first)
        let current = await service.configurationValue(); XCTAssertEqual(current, selected)
        let snapshot = await service.setupSnapshot(); XCTAssertEqual(snapshot.configuration, selected)
        XCTAssertEqual(try JSONDecoder().decode(ShaderRequestConfiguration.self, from: Data(contentsOf: root.appendingPathComponent("preferences.json"))), selected)
    }

    func testLivePreferencesRepairPreservesAcceptedSetupAndCleanupFailure() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Preserve live facts", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let job = root.appendingPathComponent(request.id.uuidString)
        try Data().write(to: job.appendingPathComponent("fail-cleanup"))
        try await service.revoke("TV"); await service.resume()
        // A queued revocation needs no discard; seed retained cleanup explicitly.
        await service.suspend()
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
        rows[0]["cleanupPending"] = true; rows[0]["cleanupFailure"] = "Independent ordinary cleanup failure"
        try JSONSerialization.data(withJSONObject: rows).write(to: root.appendingPathComponent("journal.json"))
        let live = try await recoveryService(root, script: script)
        await live.resume()
        try await waitFor { await live.recoveryStatuses().contains { $0.kind == .cleanup && $0.message.contains("Fixture cleanup unavailable") && !$0.isRunning } }
        await live.suspend()
        let accepted = await live.configurationValue(), preferences = root.appendingPathComponent("preferences.json")
        try Data("{".utf8).write(to: preferences)
        try await live.initialize(configuration: .init())
        let stillAccepted = await live.configurationValue(); XCTAssertEqual(stillAccepted, accepted)
        try JSONEncoder().encode(accepted).write(to: preferences)
        let beforeLoads = await live.acceptedMetadataLoadCount
        try await live.retryReconciliation()
        let afterLoads = await live.acceptedMetadataLoadCount, statuses = await live.recoveryStatuses()
        XCTAssertEqual(beforeLoads, afterLoads)
        XCTAssertTrue(statuses.contains { $0.kind == .cleanup && $0.message.contains("Fixture cleanup unavailable") })
        let after = await live.configurationValue(); XCTAssertEqual(after, accepted)
    }

    func testLegacyDefaultsArePreferencesOnlyAndSavedPreferencesWinRecovery() async throws {
        let (root, script) = try recoveryFixture()
        let saved = ShaderRequestConfiguration(repository: root.path, model: "authoritative", enabled: true)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        object.removeValue(forKey: "shaderTool"); object.removeValue(forKey: "reasoning")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(ShaderRequestConfiguration.self, from: legacy))
        XCTAssertEqual(try ShaderRequestConfiguration.decodePreferences(legacy), saved)
        let marker = root.appendingPathComponent("active.json"); try Data("{".utf8).write(to: marker)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: .init(repository: "/unaccepted", model: "proposal"))
        try legacy.write(to: root.appendingPathComponent("preferences.json")); try FileManager.default.removeItem(at: marker)
        try await service.retryReconciliation()
        let restored = await service.configurationValue(); XCTAssertEqual(restored, saved)
    }
}
#endif

#if os(macOS)
private final class TrustedApprovalFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    private var writes = 0
    private var failureAt: Int?
    init(_ bytes: Data?) { self.bytes = bytes }
    func read() -> Data? { lock.withLock { bytes } }
    func fail(at value: Int?) { lock.withLock { failureAt = value } }
    func write(_ data: Data) throws {
        try lock.withLock {
            writes += 1
            if failureAt == writes { throw POSIXError(.EIO) }
            bytes = data
        }
    }
}
extension ShaderRequestTests {
    func testRevocationSurvivesUnreadableMetadataAndRestartWithoutReplacingFiles() async throws {
        let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Revoke retained request", context: try context())
        _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let journal = root.appendingPathComponent("journal.json"), retained = try Data(contentsOf: journal)
        let preferences = root.appendingPathComponent("preferences.json"); try Data("{".utf8).write(to: preferences)
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "TV", name: "Trusted", tokenHash: "old-token")]))
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "revocation-fixture", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service)
        do { try await server.revoke("TV"); XCTFail("Request replay ignored unreadable metadata") } catch {}
        let envelope = try TrustedTVApprovals.decode(XCTUnwrap(trusted.read()))
        XCTAssertTrue(envelope.approvals.isEmpty); XCTAssertEqual(envelope.revocations.map(\.deviceID), ["TV"])
        do { try await server.revoke("TV") } catch {}
        XCTAssertEqual(try TrustedTVApprovals.decode(XCTUnwrap(trusted.read())).revocations, envelope.revocations)
        XCTAssertEqual(try Data(contentsOf: journal), retained)
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.contains { $0.message.contains("revocation") })
        try FileManager.default.removeItem(at: preferences)
        let restarted = try await recoveryService(root, script: script)
        let recoveredServer = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "restart-fixture", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await recoveredServer.setRequestService(restarted)
        let jobs = await restarted.allJobs(); XCTAssertEqual(jobs.first?.stage, .cancelled)
        XCTAssertTrue(try TrustedTVApprovals.decode(XCTUnwrap(trusted.read())).revocations.isEmpty)
        let next = ShaderRequest(prompt: "Replay completed", context: try context())
        _ = try await restarted.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "Another TV")
    }

    func testRevocationAcknowledgmentFailureBlocksAcceptanceAndPreservesReapproval() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Old approval work", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "TV")
        let trusted = TrustedApprovalFixture(try TrustedTVApprovals(approvals: [ApprovedTV(id: "TV", name: "Reapproved", tokenHash: "new-token")], revocations: [intent]).encoded())
        trusted.fail(at: 1)
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "ack-fixture", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service)
        let persisted = try TrustedTVApprovals.decode(XCTUnwrap(trusted.read()))
        XCTAssertEqual(persisted.revocations, [intent]); XCTAssertEqual(persisted.approvals.first?.tokenHash, "new-token")
        let jobs = await service.allJobs(); XCTAssertEqual(jobs.first?.stage, .cancelled)
        let next = ShaderRequest(prompt: "Wait for ack", context: try context())
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "TV"); XCTFail("Unacknowledged revocation allowed new work") } catch {}
        trusted.fail(at: nil); try await service.retryReconciliation()
        let complete = try TrustedTVApprovals.decode(XCTUnwrap(trusted.read()))
        XCTAssertTrue(complete.revocations.isEmpty); XCTAssertEqual(complete.approvals.first?.tokenHash, "new-token")
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "TV")
    }

    func testCoordinatorReplacementBeforeAcknowledgmentRetainsIntentForReplay() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
        let backend = TrustedBackendFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A"), ApprovedTV(id: "C", name: "C", tokenHash: "new-C")]))
        let authority = backend.coordinator(), catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"))
        let first = LocalCatalogServer(catalog: catalog, testingNamespace: "first", beforeTrustedCommit: { _ in try await gate.wait() }, trustedApprovals: authority)
        await first.setRequestService(service)
        let oldAuthorization = try await first.requestAuthorization(for: "C")
        let revoke = Task { try await first.revoke("A") }
        try await waitFor { await gate.hasEntered }
        let second = LocalCatalogServer(catalog: catalog, testingNamespace: "replacement", trustedApprovals: authority)
        let handoff = Task { await second.setRequestService(service) }
        try await waitFor { await authority.observation.queuedGeneration != nil }
        let queued = await authority.observation
        XCTAssertLessThan(try XCTUnwrap(queued.acceptedGeneration), try XCTUnwrap(queued.queuedGeneration))
        XCTAssertTrue(oldAuthorization.isCurrent); XCTAssertEqual(backend.writes, 0)
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: ShaderRequest(prompt: "Unrelated during handoff", context: try context())), deviceID: "C", authorization: oldAuthorization)
        await gate.release(); try await revoke.value; await handoff.value
        XCTAssertFalse(oldAuthorization.isCurrent)
        var persisted = try TrustedTVApprovals.decode(XCTUnwrap(backend.read()))
        XCTAssertEqual(persisted.approvals.map(\.id), ["C"]); XCTAssertEqual(persisted.approvals.first?.tokenHash, "new-C"); XCTAssertTrue(persisted.revocations.isEmpty)
        let before = await authority.observation
        XCTAssertEqual(before.encodings, 2); XCTAssertEqual(backend.writes, 2) // One revoke and one exact removal; handoff writes nothing.
        do { try await first.revoke("C"); XCTFail("Retired server wrote trusted approvals") } catch { XCTAssertTrue(error.localizedDescription.contains("replaced")) }
        let after = await authority.observation; XCTAssertEqual(after.encodings, before.encodings); XCTAssertEqual(after.writes, before.writes)
        try await second.revoke("C")
        persisted = try TrustedTVApprovals.decode(XCTUnwrap(backend.read()))
        XCTAssertEqual(backend.writes, 4)
        XCTAssertTrue(persisted.approvals.isEmpty); XCTAssertTrue(persisted.revocations.isEmpty)
        let jobs = await service.allJobs(); XCTAssertEqual(jobs.first?.stage, .cancelled)
        try await service.retryReconciliation()
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
    }

    func testCoordinatorHandoffWaitsForTrustedRemovalWithoutBlockingUnrelatedWork() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "A")
        let original = try TrustedTVApprovals(approvals: [ApprovedTV(id: "A", name: "A", tokenHash: "reapproved"), ApprovedTV(id: "B", name: "B", tokenHash: "B")], revocations: [intent]).encoded()
        let backend = TrustedBackendFixture(original), writer = DraftReplacementGate(failAfterRelease: false), file = root.appendingPathComponent("trusted-approvals")
        let authority = TrustedApprovalsCoordinator(read: { backend.read() }, write: { try writer.before(file); try backend.write($0) })
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"))
        let first = LocalCatalogServer(catalog: catalog, testingNamespace: "write-old", trustedApprovals: authority)
        writer.arm(file); defer { writer.release() }
        let prior = Task { await first.setRequestService(service) }
        try await waitFor { writer.entered }
        let old = try await first.requestAuthorization(for: "B"), oldA = try await first.requestAuthorization(for: "A")
        let second = LocalCatalogServer(catalog: catalog, testingNamespace: "write-new", trustedApprovals: authority)
        let handoff = Task { await second.setRequestService(service) }
        try await waitFor { await authority.observation.queuedGeneration != nil }
        let observation = await authority.observation
        XCTAssertTrue(observation.transitionActive); XCTAssertNotEqual(observation.acceptedGeneration, observation.queuedGeneration)
        XCTAssertTrue(old.isCurrent); XCTAssertEqual(backend.read(), original)
        do { _ = try await second.requestAuthorization(for: "B"); XCTFail("Unaccepted binding minted authorization") }
        catch { XCTAssertTrue(error.localizedDescription.contains("handoff is pending")); XCTAssertFalse(error.localizedDescription.contains("Reconnect")) }
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: ShaderRequest(prompt: "Fenced A", context: try context())), deviceID: "A", authorization: oldA); XCTFail("Pending removal released A") }
        catch { XCTAssertTrue(error.localizedDescription.contains("revocation")); XCTAssertTrue(error.localizedDescription.contains("A")) }
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: ShaderRequest(prompt: "Responsive B", context: try context())), deviceID: "B", authorization: old)
        prior.cancel() // Trusted persistence already started; cancellation cannot abandon completion.
        writer.release(); await prior.value; await handoff.value
        XCTAssertFalse(old.isCurrent)
        let remaining = try TrustedTVApprovals.decode(XCTUnwrap(backend.read())); XCTAssertTrue(remaining.revocations.isEmpty)
        let current = try await second.requestAuthorization(for: "A")
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: ShaderRequest(prompt: "Completed A", context: try context())), deviceID: "A", authorization: current)
        let count = await authority.observation.requestedGeneration
        do { try await first.start(); XCTFail("Retired server implicitly reclaimed ownership") } catch { XCTAssertTrue(error.localizedDescription.contains("replaced")) }
        let final = await authority.observation; XCTAssertEqual(final.requestedGeneration, count)
    }

    func testFailedTrustedRemovalDuringHandoffKeepsIntentAndFenceUntilRetry() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "A"), original = try TrustedTVApprovals(approvals: [ApprovedTV(id: "A", name: "A", tokenHash: "new")], revocations: [intent]).encoded()
        let backend = TrustedBackendFixture(original), writer = DraftReplacementGate(failAfterRelease: false), file = root.appendingPathComponent("trusted-approvals")
        let authority = TrustedApprovalsCoordinator(read: { backend.read() }, write: { try writer.before(file); try backend.write($0) })
        let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"))
        let first = LocalCatalogServer(catalog: catalog, testingNamespace: "failure-old", trustedApprovals: authority)
        backend.failWrites(true); writer.arm(file); defer { writer.release() }
        let prior = Task { await first.setRequestService(service) }
        try await waitFor { writer.entered }
        let second = LocalCatalogServer(catalog: catalog, testingNamespace: "failure-new", trustedApprovals: authority)
        let handoff = Task { await second.setRequestService(service) }
        try await waitFor { await authority.observation.queuedGeneration != nil }
        writer.release(); await prior.value; await handoff.value
        XCTAssertEqual(backend.read(), original)
        let diagnostic = POSIXError(.EIO).localizedDescription
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.contains { $0.message.contains(diagnostic) }, statuses.map(\.message).joined(separator: "; "))
        let authorization = try await second.requestAuthorization(for: "A"), request = ShaderRequest(prompt: "After retry", context: try context())
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "A", authorization: authorization); XCTFail("Failed removal released A") }
        catch { XCTAssertTrue(error.localizedDescription.contains("revocation")); XCTAssertTrue(error.localizedDescription.contains(diagnostic)) }
        backend.failWrites(false); try await service.retryReconciliation()
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "A", authorization: authorization)
        let complete = try TrustedTVApprovals.decode(XCTUnwrap(backend.read())); XCTAssertTrue(complete.revocations.isEmpty)
    }

    func testRejectedTrustedRevocationLeavesApprovalsAndRequestAcceptanceIntact() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let bytes = try JSONEncoder().encode([ApprovedTV(id: "TV", name: "Keep access", tokenHash: "token")])
        let trusted = TrustedApprovalFixture(bytes)
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "rejected-fixture", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service); trusted.fail(at: 1)
        do { try await server.revoke("TV"); XCTFail("Keychain failure accepted revocation") } catch {}
        XCTAssertEqual(trusted.read(), bytes)
        let afterFailure = await service.recoveryStatuses(); XCTAssertFalse(afterFailure.contains { $0.message.contains("revocation") })
        let request = ShaderRequest(prompt: "Still authorized", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await server.revoke(String(repeating: "x", count: 65536)) // Already unapproved: no intent is created.
        XCTAssertEqual(trusted.read(), bytes)
    }

    func testTrustedEnvelopeCoalescesRevocationAndReadsLegacyApprovals() throws {
        let record = ApprovedTV(id: "TV", name: "Old approval", tokenHash: "token")
        let decoded = try TrustedTVApprovals.decode(JSONEncoder().encode([record]))
        XCTAssertEqual(decoded.approvals.first?.id, record.id); XCTAssertTrue(decoded.revocations.isEmpty)
        let duplicate = RequestRevocationIntent(operationID: UUID(), deviceID: "TV")
        XCTAssertThrowsError(try TrustedTVApprovals.decode(TrustedTVApprovals(revocations: [duplicate, duplicate]).encoded()))
    }

    func testDeletionPendingDispatchRetiresWithoutResurrectingRecord() async throws {
        let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Retirement invariant", context: try context())
        _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await seed.cancelQueued(request.id)
        let journal = root.appendingPathComponent("journal.json"), operation = UUID()
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [[String: Any]])
        rows[0]["deletionPending"] = true; rows[0]["executionID"] = operation.uuidString
        rows[0]["dispatch"] = ["executionID": operation.uuidString, "priorStage": "queued", "launched": false, "retirementPending": true]
        try JSONSerialization.data(withJSONObject: rows).write(to: journal)
        try JSONEncoder().encode(request.id).write(to: root.appendingPathComponent("active.json"))
        let restarted = try await recoveryService(root, script: script)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent("active.json")))
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString)))
        let jobs = await restarted.allJobs(); XCTAssertTrue(jobs.isEmpty)
        let next = ShaderRequest(prompt: "Next independent request", context: try context())
        _ = try await restarted.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "TV2")
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testImmediateRecordTransitionsDoNotAllocateTickets() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Immediate transition", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        let before = await service.persistenceStatistics()
        try await service.revoke("TV")
        let after = await service.persistenceStatistics()
        XCTAssertEqual(after["recordTickets"], before["recordTickets"])
        let jobs = await service.allJobs(); XCTAssertEqual(jobs.first?.stage, .cancelled)
    }

    func testProgressFaultReportsRequestStageAndOperation() async throws {
        let (root, script) = try recoveryFixture(), ready = root.appendingPathComponent("origin-ready")
        try """
        import json,sys,time
        from pathlib import Path
        Path(sys.argv[3]).joinpath('worker-started').touch()
        gate=Path(sys.argv[3]).parent.joinpath('origin-ready')
        while not gate.exists(): time.sleep(.005)
        print(json.dumps(dict(event='stage',stage='implementing',message='Origin fixture')),flush=True)
        time.sleep(30)
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script,
            beforePersistenceReplacement: { if $0.lastPathComponent == "journal.json", RequestProcessIdentity.evidenceExists(ready) { throw POSIXError(.ENOSPC) } })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let request = ShaderRequest(prompt: "Origin", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        await service.resume()
        try await waitFor { RequestProcessIdentity.evidenceExists(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("worker-started")) }
        try Data().write(to: ready)
        try await waitFor { await service.recoveryStatuses().contains { $0.kind == .persistence } }
        let statuses = await service.recoveryStatuses()
        XCTAssertTrue(statuses.contains { $0.kind == .persistence && $0.message.contains(request.id.uuidString) && $0.message.contains("stage implementing operation") }, statuses.map(\.message).joined(separator: "; "))
        await service.suspend()
    }

    func testEmptyDiagnosticWrappersHaveNoDanglingOriginalLabel() {
        XCTAssertFalse(RequestWorkerOwnershipError(cause: " \n").localizedDescription.contains("Original error:"))
        XCTAssertFalse(RequestWorkerTeardownError(cause: "").localizedDescription.contains("Original error:"))
        XCTAssertTrue(RequestWorkerEvidenceError(cause: "").localizedDescription.contains("Process ownership evidence"))
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testOverlappingTrustedRevokesPreserveBothDevicesAndCoalesceDoubleClick() async throws {
        for duplicate in [false, true] {
            let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
            let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "old-A"), ApprovedTV(id: "B", name: "B", tokenHash: "old-B")]))
            let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "overlap", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeTrustedCommit: { if $0.deviceID == "A" { try await gate.wait() } })
            await server.setRequestService(service)
            let first = Task { try await server.revoke("A") }
            try await waitFor { await gate.hasEntered }
            let second = Task { try await server.revoke(duplicate ? "A" : "B") }
            try await waitFor { await server.trustedMutationWaiterCount == 1 }
            let waiting = await server.currentState; XCTAssertEqual(waiting.approved.count, 2)
            await gate.release(); try await first.value; try await second.value
            let envelope = try TrustedTVApprovals.decode(XCTUnwrap(trusted.read()))
            XCTAssertEqual(envelope.approvals.map(\.id), duplicate ? ["B"] : [])
            XCTAssertTrue(envelope.revocations.isEmpty)
            try await service.retryReconciliation()
            let status = await service.recoveryStatuses(); XCTAssertTrue(status.isEmpty)
        }
    }
    func testTrustedMutationCancellationBeforeCommitAndWhileQueuedPreservesExactApprovals() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
        let bytes = try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A"), ApprovedTV(id: "B", name: "B", tokenHash: "B")])
        let trusted = TrustedApprovalFixture(bytes)
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "cancel", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeTrustedCommit: { _ in try await gate.wait() })
        await server.setRequestService(service)
        let first = Task { try await server.revoke("A") }; try await waitFor { await gate.hasEntered }
        let queued = Task { try await server.revoke("B") }; try await waitFor { await server.trustedMutationWaiterCount == 1 }
        queued.cancel()
        do { try await queued.value; XCTFail("Queued cancellation committed") } catch is CancellationError {}
        first.cancel()
        do { try await first.value; XCTFail("Prepared cancellation committed") } catch is CancellationError {}
        XCTAssertEqual(trusted.read(), bytes)
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
    }
    func testNewRevocationJoinsReplayAndCancellationCannotAbandonTrustedCommit() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A"), ApprovedTV(id: "B", name: "B", tokenHash: "B")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "join", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeRevocationReplay: { if $0.deviceID == "A" { try await gate.wait() } })
        await server.setRequestService(service)
        let first = Task { try await server.revoke("A") }
        addTeardownBlock { first.cancel(); await gate.release() }
        try await waitFor { await gate.hasEntered }
        let second = Task { try await server.revoke("B") }
        addTeardownBlock { second.cancel(); await gate.release() }
        try await waitFor { (trusted.read().flatMap { try? TrustedTVApprovals.decode($0) }?.revocations.count) == 2 }
        first.cancel()
        var outcome: Result<Void, Error>?
        let probe = Task { outcome = await first.result }
        addTeardownBlock { probe.cancel(); await gate.release() }
        try await waitFor { outcome != nil }
        guard case .failure(let error) = try XCTUnwrap(outcome) else { return XCTFail("Cancelled caller reported success") }
        XCTAssertTrue(error is CancellationError)
        await gate.release(); try await second.value
        try await waitFor { trusted.read().flatMap { try? TrustedTVApprovals.decode($0) }?.revocations.isEmpty == true }
        let envelope = try TrustedTVApprovals.decode(XCTUnwrap(trusted.read())); XCTAssertTrue(envelope.approvals.isEmpty); XCTAssertTrue(envelope.revocations.isEmpty)
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
    }
    func testReplayFailureBelongsToItsIntentAndDoesNotSkipNewDevices() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A"), ApprovedTV(id: "B", name: "B", tokenHash: "B")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "failure", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeRevocationReplay: {
            if $0.deviceID == "A" { try await gate.wait(); throw ShaderRequestError.unavailable("A replay failed") }
        })
        await server.setRequestService(service)
        let a = Task { try await server.revoke("A") }; try await waitFor { await gate.hasEntered }
        let b = Task { try await server.revoke("B") }
        try await waitFor { (trusted.read().flatMap { try? TrustedTVApprovals.decode($0) }?.revocations.count) == 2 }
        await gate.release()
        do { try await a.value; XCTFail("Failed A appeared acknowledged") } catch { XCTAssertTrue(error.localizedDescription.contains("A replay failed")) }
        try await b.value
        let envelope = try TrustedTVApprovals.decode(XCTUnwrap(trusted.read())); XCTAssertEqual(envelope.revocations.map(\.deviceID), ["A"])
    }
    func testTrustedSnapshotRetiresProvisionalReservationsButRetainsDurableUncertainty() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), owner = UUID()
        await service.registerRevocationCoordinator(id: owner) {}
        let first = RequestRevocationIntent(operationID: UUID(), deviceID: "A"), second = RequestRevocationIntent(operationID: UUID(), deviceID: "A")
        let revision = TrustedRevocationRevision(coordinator: owner, sequence: 1)
        try await service.reserveRevocation(first, revision: revision); try await service.reserveRevocation(second, revision: revision)
        try await service.commitTrustedRevocation(second, revision: revision)
        try await service.loadTrustedRevocations([second], revision: revision)
        try await service.acknowledgeTrustedRevocation(second, revision: revision) {}
        let cleared = await service.recoveryStatuses(); XCTAssertTrue(cleared.isEmpty)
        try await service.commitTrustedRevocation(first, revision: revision)
        do { try await service.loadTrustedRevocations([], revision: revision); XCTFail("Durable uncertainty disappeared") } catch {}
        do { try await service.acknowledgeTrustedRevocation(first, revision: .init(coordinator: UUID(), sequence: 99)) {}; XCTFail("Foreign coordinator cleared evidence") } catch {}
        let retained = await service.recoveryStatuses(); XCTAssertFalse(retained.isEmpty)
    }
    func testRevocationCapacityFailurePrecedesReservationAndTrustedReplacement() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let id = String(repeating: "x", count: 65536), bytes = try JSONEncoder().encode([ApprovedTV(id: id, name: "Large ID", tokenHash: "token")])
        let trusted = TrustedApprovalFixture(bytes)
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "capacity", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service)
        do { try await server.revoke(id); XCTFail("Capacity failure accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("64 KiB")) }
        XCTAssertEqual(trusted.read(), bytes)
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testTrustedRevocationIncludesSubmissionAlreadyReplacingItsFiles() async throws {
        let (root, script) = try recoveryFixture(), gate = DraftReplacementGate(failAfterRelease: false)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, beforePersistenceReplacement: { try gate.before($0) })
        await service.suspend(); try await service.start(configuration: .init(repository: root.path, enabled: true))
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "in-flight", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service)
        let request = ShaderRequest(prompt: "Already committing", context: try context())
        gate.arm(root.appendingPathComponent(request.id.uuidString).appendingPathComponent("request.json"))
        let submitting = Task { try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "A") }
        defer { gate.release() }
        try await waitFor { gate.entered }
        let revoking = Task { try await server.revoke("A") }
        try await waitFor { await server.currentState.approved.isEmpty }
        gate.release(); _ = try await submitting.value; try await revoking.value
        let job = await service.allJobs().first; XCTAssertEqual(job?.stage, .cancelled)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("journal.json"))) as? [[String: Any]])
        XCTAssertEqual(rows.first?["revoked"] as? Bool, true)
        XCTAssertTrue(try TrustedTVApprovals.decode(XCTUnwrap(trusted.read())).revocations.isEmpty)
        await service.resume(); let running = await service.hasActiveCheckoutWork; XCTAssertFalse(running)
    }
    func testAcknowledgedRevocationRejectsOldAuthorizationButAllowsOtherTVsAndReapproval() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A"), ApprovedTV(id: "B", name: "B", tokenHash: "B")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "authorization", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service)
        let old = try await server.requestAuthorization(for: "A"), other = try await server.requestAuthorization(for: "B")
        try await server.revoke("A")
        let stale = ShaderRequest(prompt: "Old authenticated request", context: try context())
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: stale), deviceID: "A", authorization: old); XCTFail("Old authorization survived acknowledgment") }
        catch { XCTAssertTrue(error.localizedDescription.contains("access changed")) }
        let unrelated = ShaderRequest(prompt: "Other TV authorization remains valid", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: unrelated), deviceID: "B", authorization: other)
        let reapproved = ShaderRequest(prompt: "New approval lifetime", context: try context())
        let fresh = TrustedRequestAuthorization(coordinator: other.coordinator, deviceID: "A")
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: reapproved), deviceID: "A", authorization: fresh)
        let jobs = await service.allJobs(); XCTAssertEqual(Set(jobs.map(\.id)), [unrelated.id, reapproved.id])
        let statistics = await service.persistenceStatistics(); XCTAssertEqual(statistics["controlScopes"], 0)
    }
    func testPendingDeviceReplayDoesNotBlockOrRestartUnrelatedJob() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
        var code = try String(contentsOf: script, encoding: .utf8)
        code = code.replacingOccurrences(of: "while True: time.sleep(.005)", with: "while True:\n    if (job/'emit-progress').exists():\n        (job/'emit-progress').unlink(); emit('stage',stage='validating',message='Unrelated progress accepted')\n    time.sleep(.005)")
        try code.write(to: script, atomically: true, encoding: .utf8)
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "unrelated", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeRevocationReplay: { _ in try await gate.wait() })
        await server.setRequestService(service)
        let revoking = Task { try await server.revoke("A") }; try await waitFor { await gate.hasEntered }
        let request = ShaderRequest(prompt: "Unrelated B may queue and run", context: try context())
        let accepted = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "B"); XCTAssertTrue(accepted.enabled)
        let affected = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "A"); XCTAssertFalse(affected.enabled)
        await service.resume()
        let job = root.appendingPathComponent(request.id.uuidString)
        try await waitFor { RequestProcessIdentity.evidenceExists(job.appendingPathComponent("worker-started")) }
        try Data().write(to: job.appendingPathComponent("emit-progress"))
        try await waitFor { await service.allJobs().first?.message == "Unrelated progress accepted" }
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("stopping")))
        await gate.release(); try await revoking.value
        XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("worker-count"), encoding: .utf8), "1")
        await service.suspend(); try await waitFor { !(await service.hasActiveCheckoutWork) }
    }
    func testRejectedTrustedWriteDoesNotInterruptAnyRunningJob() async throws {
        for device in ["A", "B"] {
            let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), gate = RecoveryGate()
            var code = try String(contentsOf: script, encoding: .utf8)
            code = code.replacingOccurrences(of: "while True: time.sleep(.005)", with: "while True:\n    if (job/'emit-progress').exists():\n        (job/'emit-progress').unlink(); emit('stage',stage='validating',message='Prepared revoke did not interrupt')\n    time.sleep(.005)")
            try code.write(to: script, atomically: true, encoding: .utf8)
            let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A")]))
            let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "prepare", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeTrustedCommit: { _ in try await gate.wait() })
            await server.setRequestService(service)
            let request = ShaderRequest(prompt: "Running during rejected revoke", context: try context())
            _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: device)
            await service.resume()
            let job = root.appendingPathComponent(request.id.uuidString)
            try await waitFor { RequestProcessIdentity.evidenceExists(job.appendingPathComponent("worker-started")) }
            trusted.fail(at: 1)
            let revoking = Task { try await server.revoke("A") }; try await waitFor { await gate.hasEntered }
            try Data().write(to: job.appendingPathComponent("emit-progress"))
            try await waitFor { await service.allJobs().first?.message == "Prepared revoke did not interrupt" }
            await gate.release()
            do { try await revoking.value; XCTFail("Failed write accepted") } catch {}
            XCTAssertFalse(RequestProcessIdentity.evidenceExists(job.appendingPathComponent("stopping")))
            XCTAssertEqual(try String(contentsOf: job.appendingPathComponent("worker-count"), encoding: .utf8), "1")
            await service.suspend(); try await waitFor { !(await service.hasActiveCheckoutWork) }
        }
    }
    func testUnreadableApprovalsBlockTVsButAllowSafeMacPreparation() async throws {
        for enabled in [false, true] {
            let (root, script) = try recoveryFixture(), authoring = try requestAuthoringFixture(root.appendingPathComponent("authoring"))
            try """
            import json,sys
            print(json.dumps({'event':'preparePublication'}),flush=True)
            assert json.loads(sys.stdin.readline())['ok']
            print(json.dumps({'event':'publicationReady'}),flush=True)
            """.write(to: script, atomically: true, encoding: .utf8)
            let previews = ShaderPreviewGenerator(directory: root.appendingPathComponent("previews")) { _ in try PreviewPNG.gradient(colors: [[0,0,0],[1,1,1]]) }
            let catalog = DirectoryCatalog(directory: root.appendingPathComponent("catalog"), previewGenerator: previews)
            let service = ShaderRequestService(catalog: catalog, directory: root.appendingPathComponent("service"), workerScript: script)
            try await service.initialize(configuration: .init(repository: authoring.path, shaderTool: NativeShaderToolFixture.executable.path, enabled: enabled))
            let server = LocalCatalogServer(catalog: catalog, testingNamespace: "unreadable", readApprovals: { throw POSIXError(.EACCES) })
            await server.setRequestService(service)
            if enabled {
                let request = ShaderRequest(prompt: "Unknown approval state", context: try context())
                do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV"); XCTFail("Uninspected TV admitted") } catch {}
                try await service.ensurePublication(force: true)
            } else { _ = try await service.reloadRepository(authoring) }
            let publication = try await catalog.cached(); XCTAssertNotNil(publication)
            let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.contains { $0.message.contains("approval") && !$0.blocksCheckoutWork })
        }
    }
}
#endif

#if os(macOS)
private final class StartupFinalizationFailureProbe: @unchecked Sendable {
    private let lock = NSLock(); private var failures = 1
    func finalize() throws {
        try lock.withLock { if failures > 0 { failures -= 1; throw ShaderRequestError.unavailable("Unexpected finalization diagnostic") } }
    }
}
extension ShaderRequestTests {
    func testStartupUnexpectedFinalizationHasOperationalRecoveryAndRetainsAcceptedJournal() async throws {
        let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Preserve startup facts", context: try context())
        _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "A")
        let retained = try Data(contentsOf: root.appendingPathComponent("journal.json")), probe = StartupFinalizationFailureProbe()
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, beforeStartupFinalization: { try probe.finalize() })
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        let statuses = await service.recoveryStatuses()
        XCTAssertTrue(statuses.contains { $0.message.contains("Unexpected finalization diagnostic") && $0.message.contains("Retry Recovery") })
        XCTAssertFalse(statuses.contains { $0.message.contains("metadata is unreadable") })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("journal.json")), retained)
        let next = ShaderRequest(prompt: "Blocked until finalized", context: try context())
        do { _ = try await service.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "B"); XCTFail("Unfinished startup admitted work") } catch {}
        try await service.retryReconciliation()
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: next), deviceID: "B")
        let jobs = await service.allJobs(); XCTAssertEqual(Set(jobs.map(\.id)), [request.id, next.id])
    }
    func testStartupRetirementOperationalErrorKeepsExactJournalRecovery() async throws {
        let (root, script) = try recoveryFixture(), seed = try await recoveryService(root, script: script)
        let request = ShaderRequest(prompt: "Retirement counterexample", context: try context())
        _ = try await seed.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "A")
        let file = root.appendingPathComponent("journal.json"), operation = UUID()
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        rows[0]["executionID"] = operation.uuidString
        rows[0]["dispatch"] = ["executionID": operation.uuidString, "priorStage": "queued", "launched": false, "retirementPending": true]
        try JSONSerialization.data(withJSONObject: rows).write(to: file)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script, reconcileWorker: { _ in throw ShaderRequestError.unavailable("Known retirement diagnostic") })
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        let statuses = await service.recoveryStatuses()
        XCTAssertTrue(statuses.contains { $0.journal.map { RequestPaths.canonical($0) } == RequestPaths.canonical(root.appendingPathComponent(request.id.uuidString)) && $0.message.contains("Known retirement diagnostic") })
        XCTAssertFalse(statuses.contains { $0.message.contains("startup finalization failed") || $0.message.contains("metadata is unreadable") })
    }
    func testRecoveredStartupTVGuidanceRequestsVerificationInsteadOfOldMetadataError() async throws {
        let (root, script) = try recoveryFixture(), file = root.appendingPathComponent("active.json")
        try Data("{".utf8).write(to: file)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), directory: root, workerScript: script)
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, model: "restored", enabled: true))
        try FileManager.default.removeItem(at: file); try await service.retryReconciliation()
        let reply = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "TV"), setup = await service.setupSnapshot()
        XCTAssertEqual(setup.phase, .requiresVerification); XCTAssertFalse(reply.enabled)
        XCTAssertTrue(reply.message.contains("Verify setup")); XCTAssertFalse(reply.message.contains("metadata is unreadable"))
        XCTAssertEqual(setup.configuration?.repository, root.path)
    }
}
#endif

#if os(macOS)
private actor LocalRequestStateRecorder {
    private(set) var values: [ShaderRequestLocalState] = []
    func record(_ value: ShaderRequestLocalState) { values.append(value) }
    func contains(_ id: UUID, stage: ShaderRequestStatus.Stage) -> Bool { values.contains { $0.jobs.contains { $0.id == id && $0.stage == stage } } }
}
extension ShaderRequestTests {
    func testLocalStateStreamIsCoherentAndDoesNotPollSetupOrRetainControlHistory() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), recorder = LocalRequestStateRecorder()
        let before = await service.persistenceStatistics(), stream = await service.localUpdates()
        let observing = Task { for await state in stream { await recorder.record(state) } }
        defer { observing.cancel() }
        let request = ShaderRequest(prompt: "Combined state", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: request), deviceID: "TV")
        try await service.cancelQueued(request.id)
        try await waitFor { await recorder.contains(request.id, stage: .cancelled) }
        let recorded = await recorder.values
        XCTAssertFalse(recorded.isEmpty)
        for state in recorded {
            XCTAssertEqual(state.setup.configuration?.repository, root.path)
            if state.canDisableRequests { XCTAssertTrue(state.jobs.allSatisfy { $0.stage.terminal }); XCTAssertFalse(state.pendingCleanup) }
        }
        let accepted = await service.persistenceStatistics()
        for device in 0..<200 { _ = try await service.control(operation: "requestStatus", payload: .init(), deviceID: "device-\(device)") }
        let after = await service.persistenceStatistics()
        XCTAssertEqual(after["setupQueries"], before["setupQueries"])
        XCTAssertEqual(after["controlScopes"], 0)
        XCTAssertEqual(after["encodings"], accepted["encodings"])
        XCTAssertEqual(after["hashes"], accepted["hashes"])
    }
    func testTrustedEnvelopeEncodingOccursOnlyForActualMutations() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script)
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "token")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "encoding", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) })
        await server.setRequestService(service)
        let loaded = await server.trustedEncodingCount; XCTAssertEqual(loaded, 0)
        try await server.revoke("A")
        let committed = await server.trustedEncodingCount; XCTAssertEqual(committed, 2) // Revocation and exact acknowledgment.
        for _ in 0..<10 { try await server.revoke("A") }
        let unchanged = await server.trustedEncodingCount; XCTAssertEqual(unchanged, committed)
    }
    func testOlderReplayRevisionRemainsValidForItsExactDurableIntent() async throws {
        let (root, script) = try recoveryFixture(), service = try await recoveryService(root, script: script), owner = UUID()
        await service.registerRevocationCoordinator(id: owner) {}
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "A")
        let old = TrustedRevocationRevision(coordinator: owner, sequence: 1), fresh = TrustedRevocationRevision(coordinator: owner, sequence: 2)
        try await service.commitTrustedRevocation(intent, revision: old)
        try await service.loadTrustedRevocations([intent], revision: fresh)
        try await service.applyTrustedRevocation(intent, revision: old)
        do { try await service.loadTrustedRevocations([], revision: old); XCTFail("Stale snapshot cleared the current intent") } catch {}
        try await service.acknowledgeTrustedRevocation(intent, revision: fresh) {}
        let statuses = await service.recoveryStatuses(); XCTAssertTrue(statuses.isEmpty)
    }
    func testRevokedCheckoutCleanupPrecedesUnrelatedJobAndMacPublication() async throws {
        let (root, script) = try recoveryFixture(), gate = RecoveryGate()
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3])
        def emit(event,**data): print(json.dumps(dict(event=event,**data)),flush=True)
        if sys.argv[1]=='discard':
            (job/'cleanup-started').touch()
            while (job/'hold-cleanup').exists(): time.sleep(.005)
            (job/'owned-patch').unlink(missing_ok=True); emit('discarded',message='Commit abc is not on origin/main.')
        else:
            (job/'owned-patch').write_bytes(b'exact retained patch')
            (job/'worker-started').touch()
            emit('clarification',question='Choose',options=['A','B'])
        """.write(to: script, atomically: true, encoding: .utf8)
        let service = try await recoveryService(root, script: script)
        let a = ShaderRequest(prompt: "Own checkout", context: try context()), b = ShaderRequest(prompt: "Wait for cleanup", context: try context())
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: a), deviceID: "A")
        await service.resume()
        try await waitFor {
            let stage = await service.allJobs().first?.stage, active = await service.hasActiveCheckoutWork
            return stage == .awaitingClarification && !active
        }
        try await waitFor {
            guard let data = try? Data(contentsOf: root.appendingPathComponent("journal.json")), let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return false }
            return rows.first?["dispatch"] == nil
        }
        let trusted = TrustedApprovalFixture(try JSONEncoder().encode([ApprovedTV(id: "A", name: "A", tokenHash: "A")]))
        let server = LocalCatalogServer(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")), testingNamespace: "owned", readApprovals: { trusted.read() }, writeApprovals: { try trusted.write($0) }, beforeRevocationReplay: { _ in try await gate.wait() })
        await server.setRequestService(service)
        let revoking = Task { try await server.revoke("A") }; try await waitFor { await gate.hasEntered }
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: b), deviceID: "B")
        do { try await service.ensurePublication(force: true); XCTFail("Publication bypassed revoked ownership") } catch { XCTAssertTrue(error.localizedDescription.contains("owned checkout")) }
        let jobA = root.appendingPathComponent(a.id.uuidString), jobB = root.appendingPathComponent(b.id.uuidString)
        XCTAssertEqual(try Data(contentsOf: jobA.appendingPathComponent("owned-patch")), Data("exact retained patch".utf8))
        try Data().write(to: jobA.appendingPathComponent("hold-cleanup"))
        await gate.release(); try await revoking.value
        try await waitFor { RequestProcessIdentity.evidenceExists(jobA.appendingPathComponent("cleanup-started")) }
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(jobB.appendingPathComponent("worker-started")))
        let c = ShaderRequest(prompt: "May queue during verified revoked cleanup", context: try context())
        let queued = try await service.control(operation: "requestSubmit", payload: .init(request: c), deviceID: "C")
        XCTAssertTrue(queued.enabled)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(root.appendingPathComponent(c.id.uuidString).appendingPathComponent("worker-started")))
        // Do not retain the failed forced-publication retry ahead of the unrelated job.
        await service.cancelPublication()
        try FileManager.default.removeItem(at: jobA.appendingPathComponent("hold-cleanup"))
        try await waitFor { RequestProcessIdentity.evidenceExists(jobB.appendingPathComponent("worker-started")) }
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(jobA.appendingPathComponent("owned-patch")))
        let cleaned = await service.allJobs().first { $0.id == a.id }
        XCTAssertEqual(cleaned?.message, "TV access was revoked; any pushed commit remains\nCommit abc is not on origin/main.")
        await service.suspend(); try await waitFor { !(await service.hasActiveCheckoutWork) }
    }
}
#endif

#if os(macOS)
extension ShaderRequestTests {
    func testLastHostOwnerFinishesPublicationAndRetainsQueuedWork() async throws {
        let gate = RequestPreparationGate(), f = try await publicationRecoveryFixture(gate: gate), owner = f.service.retainOwner()
        addTeardownBlock { await gate.release(); await f.service.suspend() }
        let publication = Task { try await f.service.ensurePublication(force: true) }
        await f.service.resume(); try await waitFor { await gate.entered }
        let queued = ShaderRequest(prompt: "Wait for the next host", context: try context())
        _ = try await f.service.control(operation: "requestSubmit", payload: .init(request: queued), deviceID: "TV")
        owner.release(); await gate.release(); try await publication.value
        let accepted = await f.service.publicationStatus(); XCTAssertNotNil(accepted)
        try await waitFor { !(await f.service.hasActiveCheckoutWork) }
        let jobs = await f.service.allJobs(); XCTAssertEqual(jobs.first?.stage, .queued)
        XCTAssertFalse(RequestProcessIdentity.evidenceExists(f.root.appendingPathComponent(queued.id.uuidString).appendingPathComponent("worker-started")))
    }
    func testOwnerlessPublicationWaitersFailPromptlyAndNewOwnerCanRebuild() async throws {
        let f = try await publicationRecoveryFixture(), owner = f.service.retainOwner()
        let pending = Task { try await f.service.ensurePublication(force: true) }
        try await waitFor { await f.service.pendingPublicationWaiterCount == 1 }
        owner.release()
        do { try await pending.value; XCTFail("Ownerless publication succeeded") }
        catch { XCTAssertTrue(error.localizedDescription.contains("local host reconnects")) }
        // A waiter created after the release notification has the same bounded outcome.
        do { try await f.service.ensurePublication(); XCTFail("Later ownerless publication succeeded") }
        catch { XCTAssertTrue(error.localizedDescription.contains("local host reconnects")) }
        let replacement = f.service.retainOwner()
        let resumed = Task { try await f.service.ensurePublication(force: true) }
        await f.service.resume(); try await resumed.value
        let accepted = await f.service.publicationStatus(); XCTAssertNotNil(accepted)
        replacement.release(); await f.service.suspend()
    }
}
#endif
