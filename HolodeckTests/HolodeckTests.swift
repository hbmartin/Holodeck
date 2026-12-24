import XCTest
import AVFoundation
import CoreLocation
import MetalKit
import Network
import Dependencies
import Clocks
import ConcurrencyExtras
import Sentry
@testable import Holodeck
@testable import HolodeckCore
@testable import HolodeckCatalog
@testable import HolodeckRequestModel
@testable import HolodeckViewer
@testable import HolodeckLAN

@MainActor
final class HolodeckTests: XCTestCase {
    func testIdleTimerFollowsSceneForeground() throws {
        let application = UIApplication.shared
        let scene = try XCTUnwrap(application.connectedScenes.first)
        let original = application.isIdleTimerDisabled
        defer { application.isIdleTimerDisabled = original }

        let delegate = SceneDelegate()
        delegate.sceneWillEnterForeground(scene)
        XCTAssertTrue(application.isIdleTimerDisabled)
        delegate.sceneWillResignActive(scene)
        XCTAssertTrue(application.isIdleTimerDisabled)
        delegate.sceneDidEnterBackground(scene)
        XCTAssertFalse(application.isIdleTimerDisabled)
        delegate.sceneDidBecomeActive(scene)
        XCTAssertTrue(application.isIdleTimerDisabled)
        delegate.sceneDidDisconnect(scene)
        XCTAssertFalse(application.isIdleTimerDisabled)
    }

    func testCrashPayloadDropsStableIdentifiersAndKeepsBuildContext() throws {
        let event = Event(level: .fatal)
        event.user = Sentry.User(userId: "installation-id")
        event.serverName = "local-hostname"
        event.releaseName = "me.haroldmartin.Holodeck@1.0+42"
        event.dist = "42"
        event.context = ["app": ["device_app_hash": "device-id", "app_build": "42"],
                         "device": ["model": "Apple TV"]]

        let payload = try XCTUnwrap(CrashReporting.scrubIdentifiers(event)).serialize()
        let contexts = try XCTUnwrap(payload["contexts"] as? [String: [String: Any]])
        XCTAssertNil(payload["user"])
        XCTAssertNil(payload["server_name"])
        XCTAssertNil(contexts["app"]?["device_app_hash"])
        XCTAssertEqual(contexts["app"]?["app_build"] as? String, "42")
        XCTAssertEqual(contexts["device"]?["model"] as? String, "Apple TV")
        XCTAssertEqual(payload["release"] as? String, "me.haroldmartin.Holodeck@1.0+42")
        XCTAssertEqual(payload["dist"] as? String, "42")
    }

    func testDeliveryReportsOnlyOutputDefectsAndRetriesTransientFailures() async throws {
        for scenario in ["capture", "refresh", "control", "activation", "pipeline", "resource", "missing", "superseded", "success"] {
            let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
            let renderer = try makeRenderer(view: MTKView(frame: .zero, device: device))
            let service = CatalogService(initialCatalog: TestCatalog.catalog, source: CatalogSource(kind: .standard) { request, _ in
                if scenario == "refresh" { throw LocalCatalogError.timeout }
                guard case .head = request else { throw CatalogError.invalidResponse }
                return try JSONEncoder().encode(CatalogHead(revision: TestCatalog.catalog.publicationRevision))
            }, storage: .disabled)
            let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .tv)
            let scenes = DeliverySceneRenderer(); session.attach(scenes)
            await session.refreshTask?.value; await session.selectionTask?.value
            scenes.mode = scenario
            let shader = ["activation", "pipeline", "resource", "superseded"].contains(scenario) ? TestCatalog.shaders[1] : TestCatalog.initialShader
            let png = try RequestScreenshot.encode(pixels: Data([128,64,32,255]), width: 1, height: 1, bytesPerRow: 4)
            let context = ShaderRequestContext(shader: shader, screenshot: png, animationTime: 0, width: 1280, height: 720)
            var diagnostics: [String] = [], acknowledgements = 0
            let operations = TVRequestOperations(macID: { "fixture" }, control: { operation, payload, _ in
                if scenario == "control" { throw ShaderRequestError.unavailable("Host temporarily busy") }
                if operation == "requestActivated" {
                    if let diagnostic = payload.diagnostic { diagnostics.append(diagnostic) }
                    else { acknowledgements += 1 }
                }
                return ShaderRequestControlReply(enabled: true, message: "Fixture")
            }, capture: {
                if scenario == "capture" { throw ShaderRequestError.unavailable("Frame capture temporarily unavailable") }
                return context
            })
            let presenter = UIViewController()
            let controller = TVRequestsController(presenter: presenter, renderer: renderer, client: LocalCatalogClient(), session: session,
                defaults: nil, covered: { false }, operations: operations)
            var job = ShaderRequestStatus(request: ShaderRequest(prompt: "Fixture", context: context), deviceID: "TV")
            job.stage = .awaitingActivation
            job.result = ShaderRequestResult(outputKind: .edited, shaderID: scenario == "missing" ? "removed" : shader.id,
                changed: true, summary: "Fixture", approximations: [])
            controller.setForeground(true)
            await controller.deliver(job) // Delivery nonce handshake.
            await controller.deliver(job)
            controller.setForeground(false)
            XCTAssertEqual(diagnostics.count, ["missing", "activation", "pipeline"].contains(scenario) ? 1 : 0, scenario)
            XCTAssertEqual(acknowledgements, scenario == "success" ? 1 : 0, scenario)
        }
    }
    func testPerformanceSubmissionGuardSpansCaptureAndDelayedAcknowledgement() async throws {
        let gate = PerformanceSubmissionGate()
        let capture = AsyncStream<Void>.makeStream()
        let acknowledgement = AsyncStream<Void>.makeStream()
        var captures = 0, submissions = 0
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition() {
                guard ContinuousClock.now < deadline else { XCTFail("Submission fixture timed out"); throw ShaderRequestError.unavailable("Test backstop") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let submit: @MainActor () async -> Void = {
            captures += 1
            for await _ in capture.stream { break }
            submissions += 1
            for await _ in acknowledgement.stream { break }
        }
        gate.start(submit)
        try await waitUntil { captures == 1 }
        capture.continuation.yield()
        try await waitUntil { submissions == 1 }
        var monitor = ShaderPerformanceMonitor()
        monitor.reset(at: 0)
        for frame in 0..<300 {
            if monitor.presented(at: Double(frame) / 20) != nil { gate.start(submit) }
        }
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(submissions, 1)
        XCTAssertTrue(gate.isSubmitting)
        acknowledgement.continuation.yield()
        try await waitUntil { !gate.isSubmitting }
        XCTAssertFalse(gate.isSubmitting)
        gate.start(submit)
        try await waitUntil { captures == 2 }
        capture.continuation.yield()
        try await waitUntil { submissions == 2 }
        acknowledgement.continuation.yield()
        try await waitUntil { !gate.isSubmitting }
        capture.continuation.finish(); acknowledgement.continuation.finish()
        XCTAssertEqual(captures, 2)
        XCTAssertEqual(submissions, 2)
        XCTAssertFalse(gate.isSubmitting)
    }

    func testRefreshKeepsUserSelectionFailureVisibleOverPlayback() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        controller.openPickerFromRemote()
        let cards: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(cards, didSelectItemAt: IndexPath(item: 1, section: 0))
        try await waitForRequest("aurora", in: compiler)
        let selection = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.fail("aurora")
        try await waitForSelection(selection)
        var snapshot = TestCatalog.snapshot
        snapshot.manifest.shaders.reverse()
        snapshot.publicationRevision = String(repeating: "a", count: 40)
        controller.applyCatalog(try snapshot.validated())
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertEqual(status.text, "Couldn’t load Aurora. Choose another shader.")
        XCTAssertEqual((controller.view as? MTKView)?.delegate.flatMap { ($0 as? Renderer)?.activeShader?.id }, "plasma")
    }

    func testRefreshDuringSelectionKeepsPendingShaderAndCurrentPlayback() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
        try await waitForRequest("aurora", in: compiler)
        let pending = try XCTUnwrap(controller.shaderSelectionTask)
        var refreshed = TestCatalog.snapshot
        refreshed.manifest.shaders[7].updatedAt = "2026-10-10T00:00:00Z" // Moves the last scene to the front.
        refreshed.publicationRevision = String(repeating: "a", count: 40)
        controller.applyCatalog(try! refreshed.validated())
        XCTAssertEqual(controller.collectionView(collection, numberOfItemsInSection: 0), 8)
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertEqual(status.text, "Loading Aurora…")
        await compiler.complete("aurora", pipeline: pipeline)
        try await waitForSelection(pending)
        XCTAssertNil(status.text)
        controller.openPickerFromRemote()
        XCTAssertEqual(controller.indexPathForPreferredFocusedView(in: collection)?.item, 2)
    }

    func testRemovedActiveShaderKeepsPlayingAndNewSelectionIsAvailable() async throws {
        let preferences = PreferenceSpy(id: "plasma")
        let (controller, compiler, pipeline) = try await controlledController(preferences: preferences.client)
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        var refreshed = TestCatalog.snapshot
        var added = refreshed.manifest.shaders[0]
        added.id = "ninth-shader"; added.name = "Ninth Shader"
        added.sourcePath = "sources/ninth-shader.metal"
        added.previewPath = "previews/ninth-shader.png"
        refreshed.sources[added.id] = refreshed.sources["plasma"]
        refreshed.manifest.shaders.removeFirst()
        refreshed.sources.removeValue(forKey: "plasma")
        refreshed.manifest.shaders.append(added)
        refreshed.manifest.defaultShaderID = "aurora"
        refreshed.publicationRevision = String(repeating: "a", count: 40)
        controller.applyCatalog(try! refreshed.validated())
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertNil(status.text)
        XCTAssertEqual(preferences.id, "plasma")
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 0, section: 0)) // The newest scene comes first.
        try await waitForRequest("ninth-shader", in: compiler)
        let selection = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("ninth-shader", pipeline: pipeline)
        try await waitForSelection(selection)
        XCTAssertEqual(preferences.id, "ninth-shader")
    }

    func testInvalidSourceAndMissingEntryPointPreserveActiveShader() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = MTKView(frame: .zero, device: device)
        let renderer = try makeRenderer(view: view)
        let activated = try await renderer.select(TestCatalog.initialShader)
        XCTAssertTrue(activated)
        let missingFragment = TestCatalog.initialShader.source.replacingOccurrences(
            of: "fragment float4 fragmentShader", with: "fragment float4 otherFragment")
        for source in ["not valid Metal source", "#include <metal_stdlib>\nusing namespace metal;", missingFragment] {
            let bad = ShaderDefinition(id: UUID().uuidString, title: "Broken", category: .procedural,
                                       description: "", colors: [], source: source)
            do {
                try await renderer.select(bad)
                XCTFail("Invalid shaders must report an error")
            } catch {
                XCTAssertEqual(renderer.activeShader?.id, "plasma")
            }
        }
    }

    func testLatestSelectionWinsAndStaleFailuresAreIgnored() async throws {
        let (renderer, compiler, pipeline) = try await controlledRenderer()
        let older = TestCatalog.shaders[1], newer = TestCatalog.shaders[2]
        let olderTask = Task { try await renderer.select(older) }
        await compiler.waitForRequest(older.id)
        let newerTask = Task { try await renderer.select(newer) }
        await compiler.waitForRequest(newer.id)
        XCTAssertEqual(renderer.activeShader?.id, "plasma")
        await compiler.complete(newer.id, pipeline: pipeline)
        let newerActivated = try await newerTask.value
        XCTAssertTrue(newerActivated)
        await compiler.fail(older.id)
        let olderActivated = try await olderTask.value
        XCTAssertFalse(olderActivated)
        XCTAssertEqual(renderer.activeShader?.id, newer.id)

        let firstTask = Task { try await renderer.select(older) }
        await compiler.waitForRequest(older.id)
        let secondTask = Task { try await renderer.select(TestCatalog.shaders[3]) }
        await compiler.waitForRequest(TestCatalog.shaders[3].id)
        await compiler.complete(older.id, pipeline: pipeline)
        let staleActivated = try await firstTask.value
        XCTAssertFalse(staleActivated)
        await compiler.complete(TestCatalog.shaders[3].id, pipeline: pipeline)
        let latestActivated = try await secondTask.value
        XCTAssertTrue(latestActivated)
        XCTAssertEqual(renderer.activeShader?.id, "kaleidoscope")
    }

    func testDismissingPendingSelectionAndSceneActivity() async throws {
        let (renderer, compiler, pipeline) = try await controlledRenderer()
        let shader = TestCatalog.shaders[1]
        let pending = Task { try await renderer.select(shader) }
        await compiler.waitForRequest(shader.id)
        renderer.cancelPendingSelection()
        await compiler.complete(shader.id, pipeline: pipeline)
        let activated = try await pending.value
        XCTAssertFalse(activated)
        XCTAssertEqual(renderer.activeShader?.id, "plasma")

        let view = MTKView(frame: .zero, device: renderer.device)
        let lifecycleRenderer = try makeRenderer(view: view)
        XCTAssertTrue(view.isPaused)
        lifecycleRenderer.setActive(true)
        XCTAssertFalse(view.isPaused)
        lifecycleRenderer.setActive(false)
        XCTAssertTrue(view.isPaused)
    }

    func testInitialActivationKeepsPickerAndBrowsingPosition() async throws {
        let (controller, compiler, pipeline) = try await controlledController(size: Self.scrollingGallery)
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        let index = IndexPath(item: 5, section: 0)
        collection.scrollToItem(at: index, at: .centeredVertically, animated: false)
        collection.layoutIfNeeded()
        XCTAssertNotNil(collection.cellForItem(at: index))
        let offset = collection.contentOffset
        XCTAssertGreaterThan(offset.y, 0, "The grid must scroll for this check")

        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)

        let picker: UIView = try findView("shader-picker", in: controller)
        let hint: UIView = try findView("shader-hint", in: controller)
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertFalse(picker.isHidden)
        XCTAssertTrue(hint.isHidden)
        XCTAssertEqual(collection.contentOffset, offset)
        XCTAssertNil(status.text)
    }

    func testInitialLoadingContinuesAfterBackDismissal() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        controller.openPickerFromRemote()
        controller.closePickerFromRemote()
        let picker: UIView = try findView("shader-picker", in: controller)
        XCTAssertTrue(picker.isHidden)
        let loadingHint: UIView = try findView("shader-hint", in: controller)
        XCTAssertFalse(loadingHint.isHidden)
        XCTAssertTrue(loadingHint.subviewsRecursive.contains { ($0 as? UILabel)?.text == "Loading Plasma…" })

        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        let hint: UIView = try findView("shader-hint", in: controller)
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertTrue(picker.isHidden)
        XCTAssertFalse(hint.isHidden)
        XCTAssertNil(status.text)
    }

    func testInitialFailureKeepsPickerAndBrowsingPosition() async throws {
        let (controller, compiler, _) = try await controlledController(size: Self.scrollingGallery)
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        collection.scrollToItem(at: IndexPath(item: 5, section: 0), at: .centeredVertically, animated: false)
        collection.layoutIfNeeded()
        let offset = collection.contentOffset
        XCTAssertGreaterThan(offset.y, 0, "The grid must scroll for this check")
        await compiler.fail("plasma")
        try await waitForSelection(initial)
        let picker: UIView = try findView("shader-picker", in: controller)
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertFalse(picker.isHidden)
        XCTAssertEqual(collection.contentOffset, offset)
        XCTAssertEqual(status.text, "Couldn’t load Plasma. Choose another shader.")
    }

    func testStartupBackCancelsUserSelectionAndResumesPlasma() async throws {
        for selectedFails in [false, true] {
            for fallbackFirst in [false, true] {
                let (controller, compiler, pipeline) = try await controlledController()
                try await waitForRequest("plasma", in: compiler)
                let initial = try XCTUnwrap(controller.shaderSelectionTask)
                controller.openPickerFromRemote()
                let collection: UICollectionView = try findView("shader-cards", in: controller)
                controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
                try await waitForRequest("aurora", in: compiler)
                let selected = try XCTUnwrap(controller.shaderSelectionTask)
                controller.closePickerFromRemote()
                let hint: UIView = try findView("shader-hint", in: controller)
                XCTAssertFalse(hint.isHidden)
                try await waitForRequest("plasma", occurrence: 2, in: compiler)
                let fallback = try XCTUnwrap(controller.shaderSelectionTask)
                controller.openPickerFromRemote()
                let picker: UIView = try findView("shader-picker", in: controller)
                let status: UILabel = try findView("shader-status", in: controller)

                if fallbackFirst {
                    await compiler.complete("plasma", occurrence: 2, pipeline: pipeline)
                    try await waitForSelection(fallback)
                }
                let before = status.text
                if selectedFails { await compiler.fail("aurora") }
                else { await compiler.complete("aurora", pipeline: pipeline) }
                try await waitForSelection(selected)
                XCTAssertFalse(picker.isHidden)
                XCTAssertEqual(status.text, before)
                await compiler.fail("plasma", occurrence: 1)
                try await waitForSelection(initial)
                XCTAssertEqual(status.text, before)
                if !fallbackFirst {
                    await compiler.complete("plasma", occurrence: 2, pipeline: pipeline)
                    try await waitForSelection(fallback)
                }
                XCTAssertFalse(picker.isHidden)
                XCTAssertNil(status.text)
                let plasma = try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 0, section: 0)))
                XCTAssertEqual(plasma.accessibilityValue, "Now showing")
                XCTAssertTrue(hint.isHidden)
            }
        }
    }

    func testBackCancelsSelectionBeforeItsTaskStarts() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
        let canceled = try XCTUnwrap(controller.shaderSelectionTask)
        controller.closePickerFromRemote()
        try await waitForSelection(canceled)
        let auroraRequests = await compiler.requestCount("aurora")
        XCTAssertEqual(auroraRequests, 0)
        try await waitForRequest("plasma", occurrence: 2, in: compiler)
        let fallback = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", occurrence: 2, pipeline: pipeline)
        try await waitForSelection(fallback)
        await compiler.complete("plasma", occurrence: 1, pipeline: pipeline)
        try await waitForSelection(initial)
        let picker: UIView = try findView("shader-picker", in: controller)
        let hint: UIView = try findView("shader-hint", in: controller)
        XCTAssertTrue(picker.isHidden)
        XCTAssertFalse(hint.isHidden)
    }

    func testControllerBackRetainsActiveShader() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
        try await waitForRequest("aurora", in: compiler)
        let selected = try XCTUnwrap(controller.shaderSelectionTask)
        controller.closePickerFromRemote()
        controller.openPickerFromRemote()
        let status: UILabel = try findView("shader-status", in: controller)
        let before = status.text
        await compiler.complete("aurora", pipeline: pipeline)
        try await waitForSelection(selected)
        let picker: UIView = try findView("shader-picker", in: controller)
        XCTAssertFalse(picker.isHidden)
        XCTAssertEqual(status.text, before)
        XCTAssertNil(status.text)
    }

    func testBackTreatsTheGalleryAsTheTopLevel() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        XCTAssertEqual(controller.backAction, .system, "Nothing is playing yet")
        controller.openPickerFromRemote()
        XCTAssertEqual(controller.backAction, .closeGallery, "Back reveals startup loading")
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        XCTAssertEqual(controller.backAction, .system, "Back leaves from the Gallery")

        let cards: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(cards, didSelectItemAt: IndexPath(item: 1, section: 0))
        XCTAssertEqual(controller.backAction, .closeGallery, "Back cancels a loading scene")
        controller.closePickerFromRemote()
        XCTAssertEqual(controller.backAction, .openGallery)
        controller.openPickerFromRemote()

        let dialog = UIAlertController(title: "One detail needed", message: nil, preferredStyle: .alert)
        dialog.addAction(UIAlertAction(title: "Back", style: .cancel))
        controller.present(dialog, animated: true)
        try await waitForDialog(in: controller)
        XCTAssertEqual(controller.backAction, .system, "The dialog handles its own Back press")
        dialog.dismiss(animated: true)
        XCTAssertEqual(controller.backAction, .ignore)
        try await waitForNoDialog(in: controller)
    }

    func testSelectingThePlayingSceneClosesTheGalleryWithoutRestartingIt() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        controller.openPickerFromRemote()
        let cards: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(cards, didSelectItemAt: IndexPath(item: 0, section: 0))
        let picker: UIView = try findView("shader-picker", in: controller)
        XCTAssertTrue(picker.isHidden)
        XCTAssertEqual(controller.shaderSelectionTask, initial, "The playing scene must not reload")
        let requests = await compiler.requestCount("plasma")
        XCTAssertEqual(requests, 1)
    }

    func testPlayPauseIsLeftToTheSystemUnlessTheSceneReadsInput() async throws {
        for (input, environment) in [(false, false), (true, false), (false, true)] {
            let location = FakeSunLocation()
            let (controller, compiler, pipeline) = try await controlledController(sunLocation: location)
            XCTAssertEqual(location.requests, 0)
            controller.setSceneForeground(true)
            controller.setSceneActive(true)
            try await waitForRequest("plasma", in: compiler)
            let initial = try XCTUnwrap(controller.shaderSelectionTask)
            let scene = ShaderPipeline(state: pipeline.state, acceptsInteraction: input, readsEnvironment: environment)
            await compiler.complete("plasma", pipeline: scene)
            try await waitForSelection(initial)
            let playPause = try XCTUnwrap(controller.view.gestureRecognizers?.first {
                $0.allowedPressTypes.contains(NSNumber(value: UIPress.PressType.playPause.rawValue))
            })
            XCTAssertEqual(controller.gestureRecognizerShouldBegin(playPause), input || environment)
            XCTAssertEqual(location.requests, environment ? 1 : 0)
        }
    }

    /// A foreground controller that is playing Plasma, the first scene in the catalog.
    private func playingController() async throws -> (GameViewController, ControlledCompiler, ShaderPipeline) {
        let (controller, compiler, pipeline) = try await controlledController()
        controller.setSceneForeground(true)
        controller.setSceneActive(true)
        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        return (controller, compiler, pipeline)
    }

    private func playingShaderID(in controller: GameViewController) -> String? {
        ((controller.view as? MTKView)?.delegate as? Renderer)?.activeShader?.id
    }

    func testLeftAndRightPressesSwitchScenesOnlyDuringPlayback() async throws {
        let (controller, compiler, pipeline) = try await controlledController()
        controller.setSceneForeground(true)
        controller.setSceneActive(true)
        let gestures = try [UIPress.PressType.leftArrow, .rightArrow].map { press in
            try XCTUnwrap(controller.view.gestureRecognizers?.first {
                $0.allowedPressTypes == [NSNumber(value: press.rawValue)]
            })
        }
        for gesture in gestures { XCTAssertTrue(gesture.allowedTouchTypes.isEmpty, "Swipes must not switch scenes") }
        func checkGestures(_ expected: Bool, _ message: String) {
            for gesture in gestures { XCTAssertEqual(controller.gestureRecognizerShouldBegin(gesture), expected, message) }
        }

        try await waitForRequest("plasma", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        checkGestures(false, "Nothing is playing yet")
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(initial)
        checkGestures(true, "Scenes without input can still be switched")

        controller.openPickerFromRemote()
        checkGestures(false, "Arrow presses move focus in the Gallery")
        controller.switchScene(by: 1)
        XCTAssertEqual(controller.shaderSelectionTask, initial)
        controller.closePickerFromRemote()
        checkGestures(true, "Playback resumed")
        controller.setSceneActive(false)
        checkGestures(false, "The app is inactive")
    }

    func testQuickPressesAdvancePastALoadingScene() async throws {
        let (controller, compiler, pipeline) = try await playingController()
        controller.switchScene(by: 1)
        try await waitForRequest("aurora", in: compiler)
        XCTAssertEqual(playingShaderID(in: controller), "plasma", "The current scene plays while the next one loads")
        controller.switchScene(by: 1)
        let selection = try XCTUnwrap(controller.shaderSelectionTask)
        try await waitForRequest("waves", in: compiler)
        await compiler.complete("waves", pipeline: pipeline)
        try await waitForSelection(selection)
        XCTAssertEqual(playingShaderID(in: controller), "waves")
        let picker: UIView = try findView("shader-picker", in: controller)
        XCTAssertTrue(picker.isHidden)
    }

    func testSwitchingScenesWrapsAtBothEnds() async throws {
        let (controller, compiler, pipeline) = try await playingController()
        for (offset, id, occurrence) in [(-1, "iridescent", 1), (1, "plasma", 2)] {
            controller.switchScene(by: offset)
            let selection = try XCTUnwrap(controller.shaderSelectionTask)
            try await waitForRequest(id, occurrence: occurrence, in: compiler)
            await compiler.complete(id, occurrence: occurrence, pipeline: pipeline)
            try await waitForSelection(selection)
            XCTAssertEqual(playingShaderID(in: controller), id)
        }
    }

    func testReturningToThePlayingSceneCancelsTheLoadingOne() async throws {
        let (controller, compiler, pipeline) = try await playingController()
        controller.switchScene(by: 1)
        let canceled = try XCTUnwrap(controller.shaderSelectionTask)
        try await waitForRequest("aurora", in: compiler)
        controller.switchScene(by: -1)
        await compiler.complete("aurora", pipeline: pipeline)
        try await waitForSelection(canceled)
        XCTAssertEqual(playingShaderID(in: controller), "plasma")
        let requests = await compiler.requestCount("plasma")
        XCTAssertEqual(requests, 1, "The playing scene must not restart")
    }

    func testSwitchingFromARemovedSceneEntersTheGalleryOrder() async throws {
        for (offset, id) in [(1, "aurora"), (-1, "iridescent")] {
            let (controller, compiler, pipeline) = try await playingController()
            var refreshed = TestCatalog.snapshot
            refreshed.manifest.shaders.removeFirst()
            refreshed.sources.removeValue(forKey: "plasma")
            refreshed.manifest.defaultShaderID = "aurora"
            refreshed.publicationRevision = String(repeating: "a", count: 40)
            controller.applyCatalog(try refreshed.validated())
            controller.switchScene(by: offset)
            let selection = try XCTUnwrap(controller.shaderSelectionTask)
            try await waitForRequest(id, in: compiler)
            await compiler.complete(id, pipeline: pipeline)
            try await waitForSelection(selection)
            XCTAssertEqual(playingShaderID(in: controller), id)
        }
    }

    private func waitForDialog(in presenter: UIViewController) async throws {
        try await waitForExpectation(XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            presenter.presentedViewController?.isBeingPresented == false
        }, object: presenter))
    }

    private func waitForNoDialog(in presenter: UIViewController) async throws {
        try await waitForExpectation(XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            presenter.presentedViewController == nil
        }, object: presenter))
    }

    func testExplicitSelectionSupersedesInitialCompletionAndFailure() async throws {
        for initialFails in [false, true] {
            let (controller, compiler, pipeline) = try await controlledController()
            try await waitForRequest("plasma", in: compiler)
            let initial = try XCTUnwrap(controller.shaderSelectionTask)
            controller.openPickerFromRemote()
            let collection: UICollectionView = try findView("shader-cards", in: controller)
            controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
            try await waitForRequest("aurora", in: compiler)
            let selected = try XCTUnwrap(controller.shaderSelectionTask)
            await compiler.complete("aurora", pipeline: pipeline)
            try await waitForSelection(selected)

            if initialFails {
                await compiler.fail("plasma")
            } else {
                await compiler.complete("plasma", pipeline: pipeline)
            }
            try await waitForSelection(initial)

            let picker: UIView = try findView("shader-picker", in: controller)
            let hint: UIView = try findView("shader-hint", in: controller)
            let status: UILabel = try findView("shader-status", in: controller)
            XCTAssertTrue(picker.isHidden)
            XCTAssertTrue(hint.isHidden)
            XCTAssertNil(status.text)
        }
    }

    func testUnavailableRendererWithEmptyAndCachedCatalogNeverRefreshesOnReactivation() async throws {
        for cached in [false, true] {
            let counter = ControllerNetworkCounter()
            let service = CatalogService(initialCatalog: cached ? TestCatalog.catalog : nil,
                source: CatalogSource(kind: .standard) { url, _ in
                    if url.isHead { await counter.record() }
                    throw CatalogError.invalidResponse
                }, storage: .disabled)
            let controller = try await hostController(dependencies: { $0.catalogService = service },
                factory: { _ in throw RendererStartupError.metalUnavailable })
            let status: UILabel = try findView("shader-status", in: controller)
            let hint: UIView = try findView("shader-hint", in: controller)
            let spinner: UIActivityIndicatorView = try findView("shader-loading", in: controller)
            for _ in 0..<3 {
                controller.setSceneActive(false)
                controller.setSceneActive(true)
                XCTAssertEqual(status.text, RendererStartupError.metalUnavailable.localizedDescription)
                XCTAssertTrue(hint.isHidden)
                XCTAssertFalse(spinner.isAnimating)
                controller.openPickerFromRemote()
            }
            let requests = await counter.count
            XCTAssertEqual(requests, 0)
        }
    }

    func testUnavailableErrorsSurvivePickerUpdates() async throws {
        for error in [RendererStartupError.metalUnavailable, .initializationFailed] {
            let controller = try await hostController(factory: { view in
                if case .initializationFailed = error { view.device = MTLCreateSystemDefaultDevice() }
                throw error
            })
            let picker: UIView = try findView("shader-picker", in: controller)
            let hint: UIView = try findView("shader-hint", in: controller)
            let status: UILabel = try findView("shader-status", in: controller)
            let spinner: UIActivityIndicatorView = try findView("shader-loading", in: controller)
            let collection: UICollectionView = try findView("shader-cards", in: controller)
            XCTAssertNil(controller.shaderSelectionTask)
            let metalView = try XCTUnwrap(controller.view as? MTKView)
            XCTAssertTrue(metalView.isPaused)
            for _ in 0..<3 {
                controller.setSceneActive(false)
                controller.setSceneActive(true)
                XCTAssertTrue(metalView.isPaused)
                controller.openPickerFromRemote()
                controller.closePickerFromRemote()
                XCTAssertFalse(picker.isHidden)
                XCTAssertTrue(hint.isHidden)
                XCTAssertEqual(status.text, error.localizedDescription)
                XCTAssertFalse(spinner.isAnimating)
                XCTAssertFalse(collection.isUserInteractionEnabled)
            }
        }
    }

    func testPickerLayoutIsStableWhileLoadingReadyAndUnavailable() async throws {
        for size in [CGSize(width: 1920, height: 1080), CGSize(width: 1280, height: 720)] {
            let (controller, compiler, pipeline) = try await controlledController(size: size)
            try await waitForRequest("plasma", in: compiler)
            let initial = try XCTUnwrap(controller.shaderSelectionTask)
            controller.openPickerFromRemote()
            let loading = try checkPickerLayout(controller, size: size)
            await compiler.complete("plasma", pipeline: pipeline)
            try await waitForSelection(initial)
            XCTAssertEqual(try checkPickerLayout(controller, size: size), loading)
            let unavailable = try await hostController(size: size, factory: { _ in throw RendererStartupError.metalUnavailable })
            XCTAssertEqual(try checkPickerLayout(unavailable, size: size), loading)
        }
    }

    func testDeviceAndCompilerOverridesSurviveControllerConstructionScope() async throws {
        let (device, pipeline) = try await Self.controllerPipeline.value
        let compiler = ControlledCompiler()
        addTeardownBlock { await compiler.cancelAll() }
        let preferences = PreferenceSpy()
        let controller = try await hostController(preferences: preferences.client, dependencies: {
            $0.metalDevice = device
            $0.shaderCompilerFactory = { actualDevice, pixelFormat in
                XCTAssertTrue(actualDevice === device)
                XCTAssertEqual(pixelFormat, .bgra8Unorm_srgb)
                return compiler
            }
        })
        XCTAssertTrue((controller.view as? MTKView)?.device === device)
        try await waitForRequest("plasma", in: compiler)
        let selection = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(selection)
        XCTAssertEqual(preferences.writes, ["plasma"])
    }

    func testMissingMetalUsesRegisteredDeviceDependency() async throws {
        let controller = try await hostController(dependencies: { $0.metalDevice = nil })
        let status: UILabel = try findView("shader-status", in: controller)
        XCTAssertEqual(status.text, RendererStartupError.metalUnavailable.localizedDescription)
        XCTAssertNil(controller.shaderSelectionTask)
        XCTAssertTrue((controller.view as? MTKView)?.isPaused == true)
    }

    func testRendererUsesControlledTimeForPauseResumeAndSelectionReset() async throws {
        let (device, pipeline) = try await Self.controllerPipeline.value
        let compiler = ControlledCompiler()
        addTeardownBlock { await compiler.cancelAll() }
        let time = ControlledTime(value: 10)
        let view = MTKView(frame: .zero, device: device)
        let renderer = try makeRenderer(view: view, compilerFactory: { _, _ in compiler }, now: { time.value })
        renderer.setActive(true)
        let initial = Task { try await renderer.select(TestCatalog.initialShader) }
        await compiler.waitForRequest("plasma")
        await compiler.complete("plasma", pipeline: pipeline)
        let activated = try await initial.value
        XCTAssertTrue(activated)
        XCTAssertEqual(renderer.animationTime, 0)
        time.value = 12
        XCTAssertEqual(renderer.animationTime, 2)
        time.value = 13
        renderer.setActive(false)
        XCTAssertTrue(view.isPaused)
        time.value = 100
        XCTAssertEqual(renderer.animationTime, 3)
        renderer.setActive(true)
        XCTAssertFalse(view.isPaused)
        time.value = 102
        XCTAssertEqual(renderer.animationTime, 5)
        let next = Task { try await renderer.select(TestCatalog.shaders[1]) }
        await compiler.waitForRequest("aurora")
        await compiler.complete("aurora", pipeline: pipeline)
        let nextActivated = try await next.value
        XCTAssertTrue(nextActivated)
        XCTAssertEqual(renderer.animationTime, 0)
    }

    func testStartupHintUsesFourSecondClockAndCancelsWhenPickerOpens() async throws {
        // Advance virtual time and main-actor UI tasks on a deterministic test executor.
        try await withMainSerialExecutor {
            for opensPicker in [false, true] {
                let clock = TestClock()
                let (controller, compiler, pipeline) = try await controlledController(clock: clock)
                try await waitForRequest("plasma", in: compiler)
                let initial = try XCTUnwrap(controller.shaderSelectionTask)
                await compiler.complete("plasma", pipeline: pipeline)
                try await waitForSelection(initial)
                let hint: UIView = try findView("shader-hint", in: controller)
                let hintTask = try XCTUnwrap(controller.hintTask)
                await clock.advance(by: .seconds(3))
                XCTAssertFalse(hint.isHidden)
                if opensPicker {
                    controller.openPickerFromRemote()
                    XCTAssertTrue(hintTask.isCancelled)
                    XCTAssertTrue(hint.isHidden)
                    try await waitForSelection(hintTask)
                    try await clock.checkSuspension()
                    await clock.advance(by: .seconds(1))
                    XCTAssertTrue(hint.isHidden)
                } else {
                    await clock.advance(by: .seconds(1))
                    try await waitForSelection(hintTask)
                    XCTAssertTrue(hint.isHidden)
                }
            }
        }
    }

    func testSavedAbsentAndUnknownShaderIDsResolveOnceAndSaveAfterActivation() async throws {
        for savedID in [nil, "aurora", "removed-shader"] as [String?] {
            let preferences = PreferenceSpy(id: savedID)
            let (controller, compiler, pipeline) = try await controlledController(preferences: preferences.client)
            let expected = savedID == "aurora" ? "aurora" : "plasma"
            try await waitForRequest(expected, in: compiler)
            XCTAssertEqual(preferences.reads, 1)
            XCTAssertTrue(preferences.writes.isEmpty)
            let hint: UIView = try findView("shader-hint", in: controller)
            let title = expected == "aurora" ? "Aurora" : "Plasma"
            XCTAssertTrue(hint.subviewsRecursive.contains { ($0 as? UILabel)?.text == "Loading \(title)…" })
            let initial = try XCTUnwrap(controller.shaderSelectionTask)
            controller.openPickerFromRemote()
            let collection: UICollectionView = try findView("shader-cards", in: controller)
            XCTAssertEqual(controller.indexPathForPreferredFocusedView(in: collection)?.item, expected == "aurora" ? 1 : 0)
            await compiler.complete(expected, pipeline: pipeline)
            try await waitForSelection(initial)
            XCTAssertEqual(preferences.id, expected)
            XCTAssertEqual(preferences.writes, [expected])
            XCTAssertEqual(preferences.reads, 1)
        }
    }

    func testRestoredShaderFailureKeepsSavedIDAndAllowsRecovery() async throws {
        let preferences = PreferenceSpy(id: "aurora")
        let (controller, compiler, pipeline) = try await controlledController(preferences: preferences.client)
        try await waitForRequest("aurora", in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.fail("aurora")
        try await waitForSelection(initial)
        let picker: UIView = try findView("shader-picker", in: controller)
        let status: UILabel = try findView("shader-status", in: controller)
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        XCTAssertFalse(picker.isHidden)
        XCTAssertEqual(status.text, "Couldn’t load Aurora. Choose another shader.")
        XCTAssertEqual(controller.indexPathForPreferredFocusedView(in: collection)?.item, 1)
        XCTAssertEqual(preferences.id, "aurora")
        XCTAssertTrue(preferences.writes.isEmpty)
        let plasmaRequests = await compiler.requestCount("plasma")
        XCTAssertEqual(plasmaRequests, 0)
        XCTAssertEqual(controller.backAction, .system, "Idle recovery must pass Back to the system")
        controller.closePickerFromRemote()
        XCTAssertFalse(picker.isHidden, "Recovery remains visible if invoked directly")
        XCTAssertTrue(status.text?.contains("Couldn’t load Aurora") == true)
        XCTAssertNil((controller.view as? MTKView)?.delegate.flatMap { ($0 as? Renderer)?.activeShader })
        XCTAssertEqual(preferences.id, "aurora")
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 2, section: 0))
        try await waitForRequest("waves", in: compiler)
        let canceled = try XCTUnwrap(controller.shaderSelectionTask)
        XCTAssertEqual(controller.backAction, .closeGallery, "Pending recovery selection handles the first Back")
        controller.closePickerFromRemote()
        XCTAssertEqual(controller.backAction, .system)
        XCTAssertFalse(picker.isHidden)
        await compiler.complete("waves", pipeline: pipeline)
        try await waitForSelection(canceled)
        let auroraRequests = await compiler.requestCount("aurora")
        XCTAssertEqual(auroraRequests, 1, "Cancel must not automatically retry the failed startup")
        XCTAssertTrue(preferences.writes.isEmpty)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 2, section: 0))
        try await waitForRequest("waves", in: compiler)
        let recovery = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("waves", pipeline: pipeline)
        try await waitForSelection(recovery)
        XCTAssertEqual(preferences.writes, ["waves"])
    }

    func testFailedCanceledAndSupersededSelectionsNeverOverwritePreferences() async throws {
        let preferences = PreferenceSpy(id: "plasma")
        let (controller, compiler, pipeline) = try await controlledController(preferences: preferences.client)
        try await waitForRequest("plasma", in: compiler)
        let startup = try XCTUnwrap(controller.shaderSelectionTask)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
        try await waitForRequest("aurora", in: compiler)
        let selected = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.complete("aurora", pipeline: pipeline)
        try await waitForSelection(selected)
        await compiler.complete("plasma", pipeline: pipeline)
        try await waitForSelection(startup)
        XCTAssertEqual(preferences.writes, ["aurora"])

        controller.openPickerFromRemote()
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 2, section: 0))
        try await waitForRequest("waves", in: compiler)
        let failed = try XCTUnwrap(controller.shaderSelectionTask)
        await compiler.fail("waves")
        try await waitForSelection(failed)
        XCTAssertEqual(preferences.writes, ["aurora"])

        for index in [3, 4] {
            controller.collectionView(collection, didSelectItemAt: IndexPath(item: index, section: 0))
            let id = TestCatalog.shaders[index].id
            try await waitForRequest(id, in: compiler)
            let canceled = try XCTUnwrap(controller.shaderSelectionTask)
            controller.closePickerFromRemote()
            if index == 3 { await compiler.complete(id, pipeline: pipeline) } else { await compiler.fail(id) }
            try await waitForSelection(canceled)
            XCTAssertEqual(preferences.writes, ["aurora"])
            controller.openPickerFromRemote()
        }
        XCTAssertEqual(preferences.id, "aurora")
    }

    func testBackRestartsRememberedStartupAndPreservesBrowsing() async throws {
        let preferences = PreferenceSpy(id: "waves")
        let (controller, compiler, pipeline) = try await controlledController(size: Self.scrollingGallery, preferences: preferences.client)
        try await waitForRequest("waves", occurrence: 1, in: compiler)
        let initial = try XCTUnwrap(controller.shaderSelectionTask)
        controller.openPickerFromRemote()
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 1, section: 0))
        try await waitForRequest("aurora", in: compiler)
        let canceled = try XCTUnwrap(controller.shaderSelectionTask)
        controller.closePickerFromRemote()
        try await waitForRequest("waves", occurrence: 2, in: compiler)
        let resumed = try XCTUnwrap(controller.shaderSelectionTask)
        let hint: UIView = try findView("shader-hint", in: controller)
        XCTAssertTrue(hint.subviewsRecursive.contains { ($0 as? UILabel)?.text == "Loading Waves…" })
        XCTAssertTrue(preferences.writes.isEmpty)
        controller.openPickerFromRemote()
        let spinner: UIActivityIndicatorView = try findView("shader-loading", in: controller)
        XCTAssertTrue(spinner.isAnimating, "Resumed startup keeps its spinner when reopened")
        collection.scrollToItem(at: IndexPath(item: 5, section: 0), at: .centeredVertically, animated: false)
        collection.layoutIfNeeded()
        let offset = collection.contentOffset
        XCTAssertGreaterThan(offset.y, 0, "The grid must scroll for this check")
        await compiler.complete("waves", occurrence: 2, pipeline: pipeline)
        try await waitForSelection(resumed)
        XCTAssertEqual(collection.contentOffset, offset)
        await compiler.fail("aurora")
        await compiler.complete("waves", occurrence: 1, pipeline: pipeline)
        try await waitForSelection(canceled)
        try await waitForSelection(initial)
        XCTAssertEqual(preferences.writes, ["waves"])
        XCTAssertEqual(preferences.reads, 1)
    }

    func testPreferencesUserDefaultsRoundTripAndMemoryIsolation() throws {
        let suite = "Holodeck.unit-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ShaderPreferences.userDefaults(defaults)
        XCTAssertNil(preferences.lastShaderID())
        preferences.setLastShaderID("aurora")
        let reopened = ShaderPreferences.userDefaults(try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reopened.lastShaderID(), "aurora")
        preferences.setLastShaderID(nil)
        XCTAssertNil(reopened.lastShaderID())
        let first = ShaderPreferences.inMemory()
        let second = ShaderPreferences.inMemory()
        first.setLastShaderID("waves")
        XCTAssertNil(second.lastShaderID())
    }

    private static let controllerPipeline = Task { @MainActor in
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let pipeline = try await ShaderCompiler(device: device).pipeline(for: TestCatalog.initialShader)
        return (device, pipeline)
    }

    private func controlledController(size: CGSize? = nil,
                                      sunLocation: (any SunLocation)? = nil,
                                      preferences: ShaderPreferences = .inMemory(),
                                      clock: any Clock<Duration> = TestClock()) async throws -> (GameViewController, ControlledCompiler, ShaderPipeline) {
        let (device, pipeline) = try await Self.controllerPipeline.value
        let compiler = ControlledCompiler()
        addTeardownBlock { await compiler.cancelAll() }
        let controller = try await hostController(size: size, preferences: preferences, clock: clock, dependencies: {
            if let sunLocation { $0.sunLocation = { sunLocation } }
            $0.sceneEnvironment = SceneEnvironment(uniforms: { .preview }, setCoordinates: { _ in
                // Controlled rendering always uses the fixed preview.
            })
            $0.metalDevice = device
            $0.shaderCompilerFactory = { _, _ in compiler }
        })
        if let refresh = controller.catalogRefreshTask {
            try await waitForAsync("Initial catalog check finishes before injecting updates") { await refresh.value }
        }
        return (controller, compiler, pipeline)
    }

    private func hostController(size: CGSize? = nil,
                                preferences: ShaderPreferences = .inMemory(),
                                clock: any Clock<Duration> = TestClock(),
                                dependencies: (inout DependencyValues) -> Void = { _ in },
                                factory: @escaping @MainActor @Sendable (MTKView) throws -> Renderer = RendererFactoryKey.liveValue) async throws -> GameViewController {
        let storyboard = UIStoryboard(name: "Main", bundle: Bundle(for: GameViewController.self))
        let controller = try withDependencies {
            $0.context = .test
            $0.catalogService = CatalogService.offline(initialCatalog: TestCatalog.catalog, storage: TestCatalog.storage)
            $0.rendererFactory = factory
            $0.shaderPreferences = preferences
            $0.continuousClock = clock
            $0.monotonicTime = { 0 }
            dependencies(&$0)
        } operation: {
            try XCTUnwrap(storyboard.instantiateInitialViewController() as? GameViewController)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var presenter = try XCTUnwrap(scene.windows.first(where: \.isKeyWindow)?.rootViewController)
        while let presented = presenter.presentedViewController { presenter = presented }
        let hosted: UIViewController = size.map { LayoutHost(controller: controller, size: $0) } ?? controller
        hosted.modalPresentationStyle = .fullScreen
        addTeardownBlock { @MainActor in
            controller.hintTask?.cancel()
            controller.setSceneActive(false)
            controller.setSceneForeground(false)
            guard hosted.presentingViewController != nil else { return }
            let dismissed = XCTestExpectation(description: "Controller finishes disappearing")
            hosted.dismiss(animated: false) { dismissed.fulfill() }
            let result = await XCTWaiter.fulfillment(of: [dismissed], timeout: 5)
            XCTAssertEqual(result, .completed)
        }
        let appeared = XCTestExpectation(description: "Controller finishes appearing")
        presenter.present(hosted, animated: false) { appeared.fulfill() }
        try await waitForExpectation(appeared)
        hosted.view.layoutIfNeeded()
        if let host = hosted as? LayoutHost { host.configureSafeArea() }
        controller.view.layoutIfNeeded()
        return controller
    }

    private func waitForRequest(_ id: String, occurrence: Int? = nil, in compiler: ControlledCompiler) async throws {
        try await waitForAsync("Compiler receives \(id) request \(occurrence.map(String.init) ?? "next")") {
            await compiler.waitForRequest(id, occurrence: occurrence)
        }
    }

    private func waitForSelection(_ task: Task<Void, Never>) async throws {
        try await waitForAsync("Selection updates the controller") { await task.value }
    }

    private func waitForAsync(_ description: String, operation: @escaping @MainActor () async -> Void) async throws {
        let checkpoint = XCTestExpectation(description: description)
        let waiting = Task {
            await operation()
            checkpoint.fulfill()
        }
        defer { waiting.cancel() }
        try await waitForExpectation(checkpoint)
    }

    private func waitForExpectation(_ expectation: XCTestExpectation) async throws {
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
        XCTAssertEqual(result, .completed, expectation.expectationDescription)
        guard result == .completed else { throw ControllerTestError.timedOut }
    }

    private func findView<T: UIView>(_ identifier: String, in controller: GameViewController) throws -> T {
        func search(_ view: UIView) -> T? {
            if view.accessibilityIdentifier == identifier, let found = view as? T { return found }
            for child in view.subviews {
                if let found = search(child) { return found }
            }
            return nil
        }
        return try XCTUnwrap(search(controller.view), "Missing \(identifier)")
    }

    /// Fits two columns, so the eight test scenes need scrolling.
    private static let scrollingGallery = CGSize(width: 1280, height: 720)

    private func checkPickerLayout(_ controller: GameViewController, size: CGSize) throws -> CGRect {
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.view.bounds.size, size)
        XCTAssertEqual(controller.view.safeAreaInsets, UIEdgeInsets(top: 60, left: 90, bottom: 60, right: 90))
        let collection: UICollectionView = try findView("shader-cards", in: controller)
        let layout = try XCTUnwrap(collection.collectionViewLayout as? UICollectionViewFlowLayout)
        XCTAssertEqual(layout.itemSize, CGSize(width: 400, height: 260))
        let picker: UIView = try findView("shader-picker", in: controller)
        XCTAssertEqual(picker.frame, controller.view.bounds, "The Gallery fills the screen")
        if size.width == 1920 {
            let slots = try (0..<5).map { try XCTUnwrap(collection.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))).frame }
            XCTAssertEqual(Set(slots.prefix(4).map(\.minY)), [0], "Four cards share the first row")
            XCTAssertEqual(slots[4].minX, slots[0].minX)
            XCTAssertGreaterThan(slots[4].minY, slots[0].maxY)
        }
        XCTAssertGreaterThan(collection.bounds.height - collection.adjustedContentInset.top
                             - collection.adjustedContentInset.bottom, layout.itemSize.height)
        let first = try XCTUnwrap(collection.cellForItem(at: IndexPath(item: 0, section: 0)))
        let frame = first.convert(first.bounds, to: controller.view)
        let visible = collection.convert(collection.bounds, to: controller.view)
        XCTAssertEqual(visible.maxY, size.height, accuracy: 0.5, "Cards scroll to the bottom of the screen")
        let safe = controller.view.safeAreaLayoutGuide.layoutFrame
        let expanded = CGRect(x: frame.midX - first.bounds.width * 1.045 / 2,
                              y: frame.midY - first.bounds.height * 1.045 / 2,
                              width: first.bounds.width * 1.045, height: first.bounds.height * 1.045)
        XCTAssertGreaterThanOrEqual(expanded.minY, visible.minY)
        XCTAssertLessThanOrEqual(expanded.maxY, visible.maxY)
        XCTAssertTrue(safe.contains(expanded), "Focused card must fit the safe area: \(expanded), \(safe)")
        let status: UIView = try findView("shader-status-row", in: controller)
        XCTAssertGreaterThanOrEqual(status.bounds.height, 40)
        return visible
    }

    private func makeRenderer(view: MTKView,
                              compilerFactory: @escaping @Sendable (any MTLDevice, MTLPixelFormat) -> any ShaderCompiling = ShaderCompilerFactoryKey.liveValue,
                              now: @escaping @MainActor @Sendable () -> TimeInterval = { 0 }) throws -> Renderer {
        try withDependencies {
            $0.shaderCompilerFactory = compilerFactory
            $0.monotonicTime = now
        } operation: {
            try XCTUnwrap(Renderer(metalKitView: view))
        }
    }

    private func controlledRenderer() async throws -> (Renderer, ControlledCompiler, ShaderPipeline) {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let pipeline = try await ShaderCompiler(device: device).pipeline(for: TestCatalog.initialShader)
        let compiler = ControlledCompiler()
        addTeardownBlock { await compiler.cancelAll() }
        let view = MTKView(frame: .zero, device: device)
        let renderer = try makeRenderer(view: view, compilerFactory: { _, _ in compiler })
        let initial = Task { try await renderer.select(TestCatalog.initialShader) }
        await compiler.waitForRequest("plasma")
        await compiler.complete("plasma", pipeline: pipeline)
        let activated = try await initial.value
        XCTAssertTrue(activated)
        return (renderer, compiler, pipeline)
    }

}

private actor ControlledCompiler: ShaderCompiling {
    private struct Request: Hashable {
        let id: String
        let occurrence: Int
    }
    private var counts: [String: Int] = [:]
    private var requests: [Request: CheckedContinuation<ShaderPipeline, any Error>] = [:]
    private var waiters: [Request: [CheckedContinuation<Void, Never>]] = [:]
    private var canceled = false

    func pipeline(for shader: any ShaderProgram) async throws -> ShaderPipeline {
        guard !canceled else { throw CancellationError() }
        counts[shader.id, default: 0] += 1
        let request = Request(id: shader.id, occurrence: counts[shader.id]!)
        return try await withCheckedThrowingContinuation { continuation in
            requests[request] = continuation
            waiters.removeValue(forKey: request)?.forEach { $0.resume() }
        }
    }

    func requestCount(_ id: String) -> Int { counts[id, default: 0] }

    func waitForRequest(_ id: String, occurrence: Int? = nil) async {
        guard !canceled else { return }
        if let occurrence, counts[id, default: 0] >= occurrence { return }
        if occurrence == nil, requests.keys.contains(where: { $0.id == id }) { return }
        let request = Request(id: id, occurrence: occurrence ?? (counts[id, default: 0] + 1))
        await withCheckedContinuation { waiters[request, default: []].append($0) }
    }

    func complete(_ id: String, occurrence: Int? = nil, pipeline: ShaderPipeline) {
        guard let request = pendingRequest(id, occurrence: occurrence) else { return }
        requests.removeValue(forKey: request)?.resume(returning: pipeline)
    }

    func fail(_ id: String, occurrence: Int? = nil) {
        guard let request = pendingRequest(id, occurrence: occurrence) else { return }
        requests.removeValue(forKey: request)?.resume(throwing: ShaderCompilationError.missingFunction("fragmentShader"))
    }

    private func pendingRequest(_ id: String, occurrence: Int?) -> Request? {
        if let occurrence { return Request(id: id, occurrence: occurrence) }
        return requests.keys.filter { $0.id == id }.min { $0.occurrence < $1.occurrence }
    }

    func cancelAll() {
        canceled = true
        let pending = Array(requests.values)
        let waiting = waiters.values.flatMap { $0 }
        requests.removeAll()
        waiters.removeAll()
        pending.forEach { $0.resume(throwing: CancellationError()) }
        waiting.forEach { $0.resume() }
    }
}

@MainActor
private final class LayoutHost: UIViewController {
    private let controller: GameViewController
    private let size: CGSize

    init(controller: GameViewController, size: CGSize) {
        self.controller = controller
        self.size = size
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("Layout hosts are created by tests.") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            controller.view.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            controller.view.widthAnchor.constraint(equalToConstant: size.width),
            controller.view.heightAnchor.constraint(equalToConstant: size.height)
        ])
        controller.didMove(toParent: self)
    }

    func configureSafeArea() {
        view.layoutIfNeeded()
        let inherited = controller.view.safeAreaInsets
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: max(0, 60 - inherited.top),
                                                          left: max(0, 90 - inherited.left),
                                                          bottom: max(0, 60 - inherited.bottom),
                                                          right: max(0, 90 - inherited.right))
        view.layoutIfNeeded()
    }
}

@MainActor
private extension UIView {
    var subviewsRecursive: [UIView] { subviews + subviews.flatMap { $0.subviewsRecursive } }
}

private enum ControllerTestError: Error { case timedOut }

private actor ControllerNetworkCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

@MainActor
private final class PreferenceSpy {
    var id: String?
    var reads = 0
    var writes: [String?] = []

    init(id: String? = nil) { self.id = id }

    var client: ShaderPreferences {
        ShaderPreferences(lastShaderID: {
            self.reads += 1
            return self.id
        }, setLastShaderID: {
            self.id = $0
            self.writes.append($0)
        })
    }
}

@MainActor
private final class ControlledTime {
    var value: TimeInterval
    init(value: TimeInterval) { self.value = value }
}

@MainActor
extension HolodeckTests {
    private func recoveryClient(channel: TVRecoveryChannel = TVRecoveryChannel()) -> LocalCatalogClient {
        var dependencies = LocalClientDependencies()
        dependencies.usesSystemBrowser = false
        dependencies.readSecret = { _ in nil }; dependencies.writeSecret = { _, _ in }; dependencies.removeSecret = { _ in }
        dependencies.resolve = { _ in ResolvedMac(address: "192.168.1.2", port: 1234) }
        dependencies.transport = { mac, _, _, _ in
            channel.setMac(mac.id)
            return LocalClientTransport(channel: channel, fingerprint: { "test-pin" }, identityChanged: { false })
        }
        let client = LocalCatalogClient(testingNamespace: "tv-controller", dependencies: dependencies)
        addTeardownBlock { await client.stop() }
        return client
    }
    func testCatalogFailureRemainsPrimaryWhileConnectionStatusChanges() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        let client = recoveryClient()
        let service = CatalogService(source: CatalogSource(kind: .standard) { _, _ in
            throw LocalCatalogError.invalidFile("catalog.json", "Broken catalog")
        }, storage: .disabled, usesLocalNetwork: true)
        let controller = try await hostController(dependencies: {
            $0.catalogService = service; $0.localCatalogClient = client; $0.metalDevice = device; $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
        })
        let status: UILabel = try findView("shader-status", in: controller)
        let failed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in status.text == "catalog.json: Broken catalog" }, object: controller)
        try await waitForExpectation(failed)
        var state = LocalClientState(); state.status = .connected("Test Mac")
        controller.applyLocalState(state)
        let connection: UILabel = try findView("mac-connection-status", in: controller)
        XCTAssertTrue(connection.isHidden)
        let mac: UIButton = try findView("change-mac", in: controller)
        XCTAssertEqual(mac.currentTitle, "Connected to Test Mac")
        XCTAssertEqual(status.text, "catalog.json: Broken catalog")
        state.status = .permissionDenied; controller.applyLocalState(state)
        XCTAssertEqual(mac.currentTitle, "Change Mac")
        XCTAssertFalse(connection.isHidden)
        XCTAssertEqual(status.text, "catalog.json: Broken catalog")
    }

    func testDirectionalUserFocusTakesOwnershipDuringPendingRestoration() {
        var restoration = EmptyPickerFocusRestoration(pending: true)
        XCTAssertFalse(restoration.accepts(active: false, preferred: false, heading: .right))
        XCTAssertFalse(restoration.accepts(active: true, preferred: false, heading: []))
        XCTAssertTrue(restoration.pending)
        XCTAssertTrue(restoration.accepts(active: true, preferred: false, heading: .right))
        XCTAssertFalse(restoration.pending)
        // Once navigation wins, later focus updates are remembered normally.
        XCTAssertTrue(restoration.accepts(active: true, preferred: false, heading: []))
        restoration.pending = true
        XCTAssertTrue(restoration.accepts(active: true, preferred: true, heading: []))
        XCTAssertFalse(restoration.pending)
    }

    func testFocusRestorationRecognizesEmptyLocalPickerControlsAndExistingRootRules() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        for local in [false, true] {
            let client = recoveryClient()
            let service = CatalogService(source: .unavailable, storage: .disabled, usesLocalNetwork: local)
            let controller = try await hostController(dependencies: {
                $0.catalogService = service; $0.localCatalogClient = client; $0.metalDevice = device
                $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
            })
            controller.openPickerFromRemote()
            let change: UIButton = try findView("change-mac", in: controller)
            let check: UIButton = try findView("check-scene-updates", in: controller)
            XCTAssertEqual(controller.hasRestoredFocus(change), local)
            XCTAssertFalse(controller.hasRestoredFocus(check))
            XCTAssertEqual(controller.hasRestoredFocus(controller.view), !local)
            XCTAssertFalse(controller.hasRestoredFocus(UIView()))
            XCTAssertFalse(controller.hasRestoredFocus(nil))
            controller.rememberPickerFocus(check)
            controller.rememberPickerFocus(nil)
            if local {
                XCTAssertTrue(controller.preferredFocusEnvironments.first === check)
                controller.setSceneActive(false)
                controller.rememberPickerFocus(change)
                XCTAssertTrue(controller.preferredFocusEnvironments.first === check)
                XCTAssertFalse(controller.hasRestoredFocus(change))
                XCTAssertTrue(controller.hasRestoredFocus(check))
                controller.setSceneActive(true)
                XCTAssertTrue(controller.preferredFocusEnvironments.first === check)
                controller.rememberPickerFocus(change, heading: .right)
                XCTAssertTrue(controller.preferredFocusEnvironments.first === change)
                controller.setSceneActive(false)
                controller.rememberPickerFocus(check)
                XCTAssertTrue(controller.preferredFocusEnvironments.first === change)
                controller.setSceneActive(true)
                XCTAssertTrue(controller.preferredFocusEnvironments.first === change)
            }
            else { XCTAssertTrue(controller.preferredFocusEnvironments.first === controller.view) }
            controller.closePickerFromRemote()
            XCTAssertTrue(controller.hasRestoredFocus(controller.view))
            XCTAssertFalse(controller.hasRestoredFocus(check))
            controller.openPickerFromRemote()
            XCTAssertTrue(controller.preferredFocusEnvironments.first === (local ? change : controller.view))
        }
        let controller = try await hostController(dependencies: {
            $0.metalDevice = device; $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
        })
        await controller.shaderSelectionTask?.value
        controller.openPickerFromRemote()
        let cards: UICollectionView = try findView("shader-cards", in: controller)
        XCTAssertTrue(controller.hasRestoredFocus(cards))
        XCTAssertFalse(controller.hasRestoredFocus(controller.view))
        let unavailable = try await hostController(dependencies: {
            $0.catalogService = CatalogService(storage: .disabled, usesLocalNetwork: true)
            $0.localCatalogClient = recoveryClient()
        }, factory: { _ in throw RendererStartupError.metalUnavailable })
        let control: UIButton = try findView("change-mac", in: unavailable)
        XCTAssertTrue(unavailable.hasRestoredFocus(unavailable.view))
        XCTAssertFalse(unavailable.hasRestoredFocus(control))
    }
    func testTemporaryInactivityPreservesPairingWhileBackgroundStopsIt() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        let channel = TVRecoveryChannel(); let client = recoveryClient(channel: channel)
        let service = CatalogService(initialCatalog: TestCatalog.localCatalog, source: client.source, storage: .disabled, usesLocalNetwork: true)
        let controller = try await hostController(dependencies: {
            $0.catalogService = service; $0.localCatalogClient = client; $0.metalDevice = device; $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
        })
        let deadline = ContinuousClock.now + .seconds(3)
        while await client.currentBrowserID == nil {
            guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }; await Task.yield()
        }
        let browser = await client.currentBrowserID
        let mac = LocalMac(id: UUID().uuidString, name: "Test Mac", endpoint: .service(name: "Test",
            type: LocalProtocol.serviceType, domain: "local.", interface: nil), interface: nil, version: LocalProtocol.version)
        await client.discovered([mac], id: try XCTUnwrap(browser), sequence: 1)
        while true {
            if case .awaitingApproval = await client.currentState.status { break }
            guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }; await Task.yield()
        }
        let pairing = await client.currentState.status
        controller.setSceneActive(false); controller.setSceneActive(true)
        let resumed = await client.currentState.status
        XCTAssertEqual(resumed, pairing); XCTAssertEqual(channel.cancellations, 0)
        XCTAssertTrue(controller.sceneIsForeground)
        controller.setSceneForeground(false)
        while await client.currentBrowserID != nil || channel.cancellations == 0 {
            guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }; await Task.yield()
        }
        XCTAssertFalse(controller.sceneIsForeground)
    }
    func testAutomaticMacChooserDefersBehindModalAndClosesWhenRememberedMacReturns() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        let controller = try await hostController(clock: ContinuousClock(), dependencies: { $0.metalDevice = device; $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue })
        await controller.shaderSelectionTask?.value
        let other = UIAlertController(title: "Other modal", message: nil, preferredStyle: .alert)
        other.addAction(UIAlertAction(title: "OK", style: .default))
        controller.present(other, animated: false)
        var choice = LocalClientState(); choice.status = .chooseMac; choice.macChoiceID = UUID()
        controller.applyLocalState(choice)
        XCTAssertTrue(controller.presentedViewController === other)
        let disappeared = XCTestExpectation(description: "Other modal dismissed")
        other.dismiss(animated: false) { disappeared.fulfill() }
        try await waitForExpectation(disappeared)
        let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (controller.presentedViewController as? UIAlertController)?.title == "Choose a Mac"
                && controller.presentedViewController?.isBeingPresented == false
        }, object: controller)
        try await waitForExpectation(presented)
        var returning = LocalClientState(); returning.status = .connecting
        controller.applyLocalState(returning)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in controller.presentedViewController == nil }, object: controller)
        try await waitForExpectation(dismissed)
    }
    func testCanceledMacChooserDoesNotReopenForSameAbsenceEpisode() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        let controller = try await hostController(clock: ContinuousClock(), dependencies: { $0.metalDevice = device; $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue })
        await controller.shaderSelectionTask?.value
        var choice = LocalClientState(); choice.status = .chooseMac; choice.macChoiceID = UUID()
        controller.applyLocalState(choice)
        let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            controller.presentedViewController is UIAlertController && controller.presentedViewController?.isBeingPresented == false
        }, object: controller)
        try await waitForExpectation(presented)
        controller.cancelMacChoice()
        let dismissed = XCTestExpectation(description: "Canceled chooser dismissed")
        controller.presentedViewController?.dismiss(animated: false) { dismissed.fulfill() }
        try await waitForExpectation(dismissed)
        controller.applyLocalState(choice)
        await Task.yield()
        XCTAssertNil(controller.presentedViewController)
    }
}

private nonisolated final class TVRecoveryChannel: LocalRequestConnection, @unchecked Sendable {
    private let lock = NSLock(); private var macID = ""; private var canceled = 0
    var cancellations: Int { lock.withLock { canceled } }
    func setMac(_ id: String) { lock.withLock { macID = id } }
    func start() async throws {}
    func pairingCode() async throws -> String { "123456" }
    func cancel() { lock.withLock { canceled += 1 } }
    func exchange(_ packet: LocalPacket) async throws -> LocalPacket {
        var message = LocalMessage(operation: "ok")
        if packet.message.operation == "hello" { message.serverID = lock.withLock { macID } }
        else { message.operation = "pending" }
        return LocalPacket(message: message)
    }
}

@MainActor private final class DeliverySceneRenderer: SceneRendering {
    var activeShader: ShaderDefinition?
    var mode = "success"
    func select(_ shader: ShaderDefinition) async throws -> Bool {
        if mode == "activation" { throw ShaderCompilationError.missingFunction("fragmentShader") }
        if mode == "pipeline" {
            throw ShaderCompilationError.pipelineInterface(NSError(domain: "AGXMetalTest", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Fragment input(s) mismatching vertex shader output type(s)"]))
        }
        if mode == "resource" { throw NSError(domain: "AGXMetalTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "Out of memory"]) }
        if mode == "superseded" { return false }
        activeShader = shader; return true
    }
    func cancelPendingSelection() {}
    func setActive(_ active: Bool) {}
}

@MainActor private final class FakePhotoCamera: PhotoCamera {
    let preview = UIView()
    var onDisconnect: (() -> Void)?
    var onInterruptionChanged: ((Bool) -> Void)?
    /// What each start does. Later ones succeed.
    var starts: [Result<Bool, any Error>] = []
    var failsCaptures = 0
    var disconnectsAfterCapture = false
    let picture = try! RequestScreenshot.encode(pixels: Data([128, 64, 32, 255]), width: 1, height: 1, bytesPerRow: 4)
    private(set) var captures = 0
    private(set) var stops = 0

    var waitForPicker = false
    var picker: CheckedContinuation<Void, Never>?
    private(set) var starting = false
    private(set) var overlappingStarts = false
    func start(presenting _: UIViewController) async throws -> Bool {
        if starting { overlappingStarts = true }
        starting = true
        defer { starting = false }
        if waitForPicker {
            waitForPicker = false
            await withCheckedContinuation { picker = $0 }
        }
        return try starts.isEmpty ? true : starts.removeFirst().get()
    }
    func capture() async throws -> Data {
        captures += 1
        if captures <= failsCaptures { throw PhotoCameraError.captureFailed }
        // Runs once the caller has the picture and waits for it to be encoded.
        if disconnectsAfterCapture { Task { onDisconnect?() } }
        return picture
    }
    func stop() { stops += 1 }
}

/// A scripted Mac for shader requests.
@MainActor private final class RequestMac {
    /// Nil while the TV has no approved Mac.
    var id: String? = "Mac A"
    var connected = true
    var revision: String?
    /// Runs when a submission leaves the TV, before the Mac answers.
    var onSubmit: (() -> Void)?
    var losesSubmissions = false
    var captureFailures = 0
    private(set) var captures = 0
    private(set) var submissions: [ShaderRequest] = []
    private(set) var deliveryAttempts = 0
    var jobs: [ShaderRequestStatus] = []
    private(set) var context: ShaderRequestContext

    init() throws { context = try Self.capturedContext(of: TestCatalog.initialShader) }
    func play(_ shader: ShaderDefinition) throws { context = try Self.capturedContext(of: shader) }
    private static func capturedContext(of shader: ShaderDefinition) throws -> ShaderRequestContext {
        let png = try RequestScreenshot.encode(pixels: Data([128, 64, 32, 255]), width: 1, height: 1, bytesPerRow: 4)
        return ShaderRequestContext(shader: shader, screenshot: png, animationTime: 0, width: 1280, height: 720)
    }

    var operations: TVRequestOperations {
        TVRequestOperations(macID: { self.id }, control: { [self] operation, payload, expectedMac in
            if operation == "requestDelivery" { deliveryAttempts += 1 }
            guard expectedMac == id else { throw LocalCatalogError.disconnected }
            guard connected else { throw LocalCatalogError.timeout }
            if operation == "requestSubmit", let request = payload.request {
                submissions.append(request)
                onSubmit?()
                if losesSubmissions { throw LocalCatalogError.timeout }
                jobs.append(ShaderRequestStatus(request: request, deviceID: "TV"))
            }
            let matching = payload.requestID.map { id in jobs.filter { $0.id == id } } ?? jobs
            return ShaderRequestControlReply(enabled: true, message: "Ready", jobs: matching, publicationRevision: revision)
        }, capture: { [self] in
            captures += 1
            if captures <= captureFailures { throw ShaderRequestError.unavailable("Frame capture failed.") }
            return context
        })
    }
}

@MainActor
extension HolodeckTests {
    private func requestController(_ mac: RequestMac, reconnectTimeout: Duration = .milliseconds(200),
                                   defaults: UserDefaults? = nil) async throws
        -> (UIViewController, TVRequestsController, ViewerSession) {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try makeRenderer(view: MTKView(frame: .zero, device: device))
        let session = ViewerSession(catalogService: CatalogService.offline(initialCatalog: TestCatalog.catalog, storage: TestCatalog.storage),
                                    preferences: .inMemory(), policy: .tv)
        session.attach(DeliverySceneRenderer())
        await session.refreshTask?.value; await session.selectionTask?.value

        let presenter = UIViewController()
        presenter.modalPresentationStyle = .fullScreen
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var root = try XCTUnwrap(scene.windows.first(where: \.isKeyWindow)?.rootViewController)
        while let presented = root.presentedViewController { root = presented }
        let appeared = XCTestExpectation(description: "Presenter appears")
        root.present(presenter, animated: false) { appeared.fulfill() }
        try await waitForExpectation(appeared)

        let controller = TVRequestsController(presenter: presenter, renderer: renderer, client: LocalCatalogClient(), session: session,
            defaults: defaults, covered: { presenter.presentedViewController != nil }, operations: mac.operations, reconnectTimeout: reconnectTimeout)
        addTeardownBlock { @MainActor in
            controller.setForeground(false)
            let dismissed = XCTestExpectation(description: "Presenter disappears")
            root.dismiss(animated: false) { dismissed.fulfill() }
            await XCTWaiter.fulfillment(of: [dismissed], timeout: 5)
        }
        var state = LocalClientState(); state.status = .connected("Test Mac"); state.requestsSupported = true; state.photosSupported = true
        controller.applyConnection(state)
        controller.setForeground(true)
        try await waitUntil("requests are available") { controller.canInput }
        return (presenter, controller, session)
    }

    /// Status polls run every two seconds.
    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out until \(description)"); throw ControllerTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Opens the keyboard and returns its hidden text field.
    private func openKeyboard(_ controller: TVRequestsController, in presenter: UIViewController, photo: Data? = nil) async throws -> UITextField {
        // An earlier keyboard may still be closing.
        try await waitForNoDialog(in: presenter)
        controller.compose(photo: photo)
        XCTAssertTrue(controller.isTyping, "The keyboard opens without a dialog")
        XCTAssertFalse(presenter.presentedViewController is UIAlertController)
        return try XCTUnwrap(presenter.view.subviewsRecursive.compactMap { $0 as? UITextField }
            .first { $0.accessibilityIdentifier == "shader-request-input" })
    }

    private func pressDone(_ field: UITextField, typing text: String? = nil) {
        if let text { field.text = text }
        field.sendActions(for: .editingDidEndOnExit)
    }

    /// Closes the keyboard without Done or Back, like Control Center can.
    private func interrupt(_ field: UITextField, typing text: String, _ controller: TVRequestsController) async throws {
        field.text = text
        field.resignFirstResponder()
        try await waitUntil("the keyboard closes") { !controller.isTyping }
        try await Task.sleep(for: .milliseconds(300))
    }

    private func requestMessage(in presenter: UIViewController) -> String {
        guard let overlay = presenter.view.subviewsRecursive.first(where: { $0.accessibilityIdentifier == "request-progress" }),
              !overlay.isHidden else { return "" }
        return overlay.subviewsRecursive.compactMap { ($0 as? UILabel)?.text }.joined()
    }

    func testOnlyDoneSubmitsTheTypedPrompt() async throws {
        let mac = try RequestMac()
        let (presenter, controller, _) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        try await interrupt(field, typing: "Make it", controller)
        XCTAssertTrue(mac.submissions.isEmpty)

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it", "An interruption keeps the text")
        pressDone(field, typing: "  ")
        XCTAssertFalse(controller.isTyping)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(mac.submissions.isEmpty)

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "")
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions.first?.prompt, "Make it warmer")
    }

    func testInterruptedTextKeepsItsOriginalScene() async throws {
        let mac = try RequestMac()
        let (presenter, controller, session) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        try await waitUntil("the initial scene is captured") { mac.captures == 1 }
        try await interrupt(field, typing: "Make it warmer", controller)
        XCTAssertTrue(requestMessage(in: presenter).hasPrefix("Your text is kept"))
        await session.select(TestCatalog.shaders[1]).value
        try mac.play(TestCatalog.shaders[1])

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
        let explanation = try XCTUnwrap(field.inputAccessoryView as? UILabel)
        XCTAssertTrue(explanation.text?.contains("This request is about \(TestCatalog.initialShader.title)") == true)
        pressDone(field)
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions[0].context?.shaderID, TestCatalog.initialShader.id)
        XCTAssertEqual(mac.captures, 1)
    }

    func testInterruptedTextExplainsAFailedCapture() async throws {
        let mac = try RequestMac()
        // Only the last attempt after the interruption can succeed, and by then another scene is playing.
        mac.captureFailures = 3
        let (presenter, controller, session) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        try await interrupt(field, typing: "Make it warmer", controller)
        await session.select(TestCatalog.shaders[1]).value
        try mac.play(TestCatalog.shaders[1])
        try await waitUntil("the change is explained") {
            requestMessage(in: presenter).contains("Another scene started playing first.\nYour text is kept")
        }
        XCTAssertTrue(mac.submissions.isEmpty)

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
        pressDone(field)
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions[0].context?.shaderID, TestCatalog.shaders[1].id)
    }

    func testInterruptedChangeIsAboutTheScenePlayingWhenItWasTyped() async throws {
        let mac = try RequestMac()
        let (reopened, presenter, controller, session) = try await reopenedDraftWithAnotherScenePlaying(mac)
        try await interrupt(reopened, typing: "Make this one slower", controller)
        XCTAssertEqual(mac.captures, 2)
        await session.select(TestCatalog.initialShader).value
        try mac.play(TestCatalog.initialShader)

        let field = try await openKeyboard(controller, in: presenter)
        let explanation = try XCTUnwrap(field.inputAccessoryView as? UILabel)
        XCTAssertTrue(explanation.text?.contains("This request is about \(TestCatalog.shaders[1].title)") == true)
        pressDone(field)
        try await waitUntil("the changed request is sent") { mac.submissions.count == 2 }
        XCTAssertEqual(mac.submissions[1].prompt, "Make this one slower")
        XCTAssertEqual(mac.submissions[1].context?.shaderID, TestCatalog.shaders[1].id)
        XCTAssertEqual(mac.captures, 2)
    }

    func testBackDiscardsTheTypedText() async throws {
        let mac = try RequestMac()
        let (presenter, controller, _) = try await requestController(mac)
        var closed = 0
        controller.onInputClosed = { closed += 1 }
        var field = try await openKeyboard(controller, in: presenter)
        field.text = "Make it warmer"
        field.delegate?.textFieldDidEndEditing?(field, reason: .cancelled)
        XCTAssertFalse(controller.isTyping)
        try await waitUntil("the presenter takes over") { closed == 1 }
        XCTAssertEqual(requestMessage(in: presenter), "")
        field.resignFirstResponder()

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "")
        XCTAssertTrue(mac.submissions.isEmpty)
    }

    func testDiscardingKeptTextClearsOnlyItsMessage() async throws {
        let mac = try RequestMac()
        let (presenter, controller, _) = try await requestController(mac)
        func back(_ field: UITextField) {
            field.delegate?.textFieldDidEndEditing?(field, reason: .cancelled)
            field.resignFirstResponder()
        }
        for pressesDone in [false, true] {
            try await interrupt(openKeyboard(controller, in: presenter), typing: "Make it warmer", controller)
            XCTAssertTrue(requestMessage(in: presenter).contains("Your text is kept"))
            let field = try await openKeyboard(controller, in: presenter)
            if pressesDone { pressDone(field, typing: " ") } else { back(field) }
            XCTAssertEqual(requestMessage(in: presenter), "")
        }

        mac.connected = false
        try await waitUntil("the outage is noticed") { !controller.canInput }
        controller.compose()
        let unrelated = requestMessage(in: presenter)
        XCTAssertFalse(unrelated.isEmpty)
        mac.connected = true
        try await waitUntil("the Mac reconnects") { controller.canInput }
        back(try await openKeyboard(controller, in: presenter))
        XCTAssertEqual(requestMessage(in: presenter), unrelated)
    }

    func testDoneWhileDisconnectedKeepsTheTextAndFrame() async throws {
        let mac = try RequestMac()
        let (presenter, controller, _) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        mac.connected = false
        try await waitUntil("the outage is noticed") { !controller.canInput }
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the outage is explained") { requestMessage(in: presenter).contains("isn’t connected") }
        XCTAssertTrue(requestMessage(in: presenter).contains("Your text is kept"))
        XCTAssertTrue(mac.submissions.isEmpty)

        mac.connected = true
        try await waitUntil("the Mac reconnects") { controller.canInput }
        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
        pressDone(field)
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions.first?.prompt, "Make it warmer")
        XCTAssertEqual(mac.captures, 1, "Unchanged text keeps the original frame")
    }

    func testDoneDuringABriefDisconnectionSendsAfterReconnecting() async throws {
        let mac = try RequestMac()
        let (presenter, controller, _) = try await requestController(mac, reconnectTimeout: .seconds(8))
        let field = try await openKeyboard(controller, in: presenter)
        mac.connected = false
        try await waitUntil("the outage is noticed") { !controller.canInput }
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the wait is explained") { requestMessage(in: presenter).contains("Reconnecting to your Mac") }
        XCTAssertTrue(mac.submissions.isEmpty)
        mac.connected = true
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
    }

    func testDoneRetriesAFailedCapture() async throws {
        let mac = try RequestMac()
        mac.captureFailures = 2
        let (presenter, controller, _) = try await requestController(mac)
        let field = try await openKeyboard(controller, in: presenter)
        try await waitUntil("the capture fails twice") { mac.captures == 2 }
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.captures, 3)
        XCTAssertEqual(mac.submissions.first?.prompt, "Make it warmer")
    }

    func testRetriedCaptureDoesNotSendAnotherScene() async throws {
        let mac = try RequestMac()
        mac.captureFailures = 1
        let (presenter, controller, session) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        try await waitUntil("the first capture fails") { mac.captures == 1 }
        pressDone(field, typing: "Make it warmer")
        await session.select(TestCatalog.shaders[1]).value
        try mac.play(TestCatalog.shaders[1])
        try await waitUntil("the change is explained") {
            requestMessage(in: presenter).contains("Another scene started playing first.\nYour text is kept")
        }
        XCTAssertTrue(mac.submissions.isEmpty)

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
        XCTAssertNil(field.inputAccessoryView)
        pressDone(field)
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions[0].context?.shaderID, TestCatalog.shaders[1].id)
    }

    func testCaptureFailureIsExplainedAndKeepsTheText() async throws {
        let mac = try RequestMac()
        mac.captureFailures = 4
        let (presenter, controller, _) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the failure is explained") {
            requestMessage(in: presenter).contains("Couldn’t capture the scene. Frame capture failed.")
        }
        XCTAssertTrue(mac.submissions.isEmpty)
        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
        pressDone(field)
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
    }

    func testRequestThatNeverReachedTheMacIsKeptForAnotherTry() async throws {
        let mac = try RequestMac()
        mac.losesSubmissions = true
        let (presenter, controller, _) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the first attempt is lost") { mac.submissions.count == 1 }
        mac.losesSubmissions = false
        try await waitUntil("the loss is explained") { requestMessage(in: presenter).contains("didn’t reach your Mac") }
        XCTAssertFalse(controller.isTyping, "The keyboard waits for Select")

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
        XCTAssertNil(field.inputAccessoryView)
        pressDone(field)
        try await waitUntil("the request is sent again") { mac.submissions.count == 2 }
        XCTAssertEqual(mac.submissions[0], mac.submissions[1], "The Mac recognizes an identical request")
        XCTAssertEqual(mac.captures, 1)
    }

    /// Loses a request about the initial scene, then reopens it while the second scene plays.
    private func reopenedDraftWithAnotherScenePlaying(_ mac: RequestMac) async throws
        -> (UITextField, UIViewController, TVRequestsController, ViewerSession) {
        mac.losesSubmissions = true
        let (presenter, controller, session) = try await requestController(mac)
        var field = try await openKeyboard(controller, in: presenter)
        try await waitUntil("the initial scene is captured") { mac.captures == 1 }
        await session.select(TestCatalog.shaders[1]).value
        try mac.play(TestCatalog.shaders[1])
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the first attempt is lost") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions[0].context?.shaderID, TestCatalog.initialShader.id)
        mac.losesSubmissions = false
        try await waitUntil("the loss is explained") { requestMessage(in: presenter).contains("didn’t reach your Mac") }
        field = try await openKeyboard(controller, in: presenter)
        let explanation = try XCTUnwrap(field.inputAccessoryView as? UILabel)
        XCTAssertTrue(explanation.text?.contains("This request is about \(TestCatalog.initialShader.title)") == true)
        return (field, presenter, controller, session)
    }

    func testLateArrivalKeepsEditedPrompt() async throws {
        let mac = try RequestMac()
        let (field, _, controller, _) = try await reopenedDraftWithAnotherScenePlaying(mac)
        field.text = "Different prompt"
        mac.jobs = [ShaderRequestStatus(request: mac.submissions[0], deviceID: "TV")]
        try await waitUntil("original arrives") { controller.blocksBrowsing }
        mac.jobs[0].stage = .completed
        try await waitUntil("original completes") { controller.canInput }
        XCTAssertTrue(controller.isTyping)
        XCTAssertEqual(field.text, "Different prompt")
        XCTAssertNil(field.inputAccessoryView)
        pressDone(field)
        try await waitUntil("new prompt arrives") { mac.submissions.count == 2 }
        XCTAssertEqual(mac.submissions[1].context, mac.context)
        XCTAssertNotEqual(mac.submissions[1].id, mac.submissions[0].id)
    }

    func testLateArrivalClosesUnchangedRetry() async throws {
        let mac = try RequestMac()
        let (_, presenter, controller, _) = try await reopenedDraftWithAnotherScenePlaying(mac)
        mac.jobs = [ShaderRequestStatus(request: mac.submissions[0], deviceID: "TV")]
        mac.jobs[0].stage = .completed
        try await waitUntil("retry closes") { !controller.isTyping }
        let field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "")
        XCTAssertEqual(mac.submissions.count, 1)
    }

    func testReconnectingToAnotherMacKeepsDraftOnOriginalMac() async throws {
        let mac = try RequestMac()
        let (presenter, controller, session) = try await requestController(mac, reconnectTimeout: .seconds(8))
        let field = try await openKeyboard(controller, in: presenter)
        mac.connected = false
        try await waitUntil("connection lost") { !controller.canInput }
        pressDone(field, typing: "Only for A")
        try await waitUntil("waiting for A") { requestMessage(in: presenter).contains("Reconnecting") }
        let scene = TestCatalog.initialShader
        let changed = ShaderDefinition(id: scene.id, title: scene.title, category: scene.category,
            description: scene.description, colors: scene.colors, source: scene.source + "\n// Mac B")
        await session.select(changed).value
        try mac.play(changed)
        mac.id = "Mac B"
        mac.connected = true
        try await waitUntil("B connected") { controller.canInput }
        let other = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(other.text, "")
        XCTAssertTrue(mac.submissions.isEmpty)
        mac.id = "Mac A"
        try await waitUntil("A reconnected") { !controller.isTyping && controller.canInput }
        let original = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(original.text, "Only for A")
        XCTAssertNotNil(original.inputAccessoryView)
        pressDone(original)
        try await waitUntil("A receives the original request") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions[0].context?.sourceHash, scene.sourceHash)
    }

    private func requestDefaults() throws -> UserDefaults {
        let suite = "requests-" + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testLeavingAMacHidesItsPendingRequestUntilItReturns() async throws {
        for losesRequestSupport in [false, true] {
            let mac = try RequestMac()
            let (presenter, controller, _) = try await requestController(mac, defaults: requestDefaults())
            pressDone(try await openKeyboard(controller, in: presenter), typing: "Make it warmer")
            // Browsing locks as soon as submission starts, before the Mac receives it.
            try await waitUntil("the request runs") { mac.jobs.count == 1 && controller.blocksBrowsing }
            mac.connected = false
            try await waitUntil("the outage is explained") { requestMessage(in: presenter).contains("Reconnecting to your Mac") }
            var state = LocalClientState(); state.status = .connected("Another Mac")
            if losesRequestSupport { controller.applyConnection(state) } else { mac.id = nil }
            try await waitUntil("the old request is hidden") { requestMessage(in: presenter).isEmpty }

            mac.id = "Mac A"; mac.connected = true
            state.requestsSupported = true
            controller.applyConnection(state)
            try await waitUntil("the request returns with its Mac") { controller.blocksBrowsing }
            XCTAssertEqual(mac.submissions.count, 1)
            controller.setForeground(false)
        }
    }

    func testLostRequestIsExplainedAfterReturningToItsMac() async throws {
        let mac = try RequestMac()
        let (presenter, controller, _) = try await requestController(mac, defaults: requestDefaults())
        mac.losesSubmissions = true
        mac.onSubmit = { mac.id = "Mac B" }
        pressDone(try await openKeyboard(controller, in: presenter), typing: "Make it warmer")
        try await waitUntil("B connects") { mac.submissions.count == 1 && controller.canInput }
        XCTAssertFalse(requestMessage(in: presenter).contains("didn’t reach your Mac"))
        mac.onSubmit = nil; mac.losesSubmissions = false
        mac.id = "Mac A"
        try await waitUntil("the loss is explained") { requestMessage(in: presenter).contains("didn’t reach your Mac") }
        let field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make it warmer")
    }

    func testLeavingDuringARefreshKeepsAFinishedJobsResult() async throws {
        let mac = try RequestMac()
        let (presenter, controller, session) = try await requestController(mac)
        mac.jobs = [ShaderRequestStatus(request: ShaderRequest(purpose: .performance, origin: .automatic, prompt: "Faster",
                                                               context: mac.context), deviceID: "TV")]
        try await waitUntil("the job is shown") { requestMessage(in: presenter).contains("Optimizing") }
        session.onEvent = { event in
            guard case .catalogLoading = event else { return }
            controller.setForeground(false)
        }
        mac.jobs[0].stage = .failed; mac.jobs[0].message = "No faster version was found."
        var ready = ShaderRequestStatus(request: ShaderRequest(purpose: .performance, origin: .automatic, prompt: "Faster",
                                                               context: mac.context), deviceID: "TV")
        ready.stage = .awaitingActivation
        ready.result = ShaderRequestResult(outputKind: .edited, shaderID: mac.context.shaderID, changed: true, summary: "Fixture")
        mac.jobs.insert(ready, at: 0)
        mac.revision = "next"
        try await waitUntil("the failure is explained") { requestMessage(in: presenter).contains("No faster version was found.") }
        XCTAssertEqual(mac.deliveryAttempts, 0, "A cancelled poll leaves delivery to the next one")
    }

    func testEditedRetryRejectsNewSourceUnderSameID() async throws {
        let mac = try RequestMac()
        let (field, presenter, controller, session) = try await reopenedDraftWithAnotherScenePlaying(mac)
        mac.captureFailures = mac.captures + 1
        pressDone(field, typing: "Make this one slower")
        try await waitUntil("first capture fails") { mac.captures == mac.captureFailures }
        let scene = TestCatalog.shaders[1]
        let changed = ShaderDefinition(id: scene.id, title: scene.title, category: scene.category,
            description: scene.description, colors: scene.colors, source: scene.source + "\n// updated")
        await session.select(changed).value
        try mac.play(changed)
        try await waitUntil("change explained") { requestMessage(in: presenter).contains("Another scene") }
        XCTAssertEqual(mac.submissions.count, 1)
        let reopened = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(reopened.text, "Make this one slower")
    }

    func testChangedDraftIsAboutTheScenePlayingNow() async throws {
        let mac = try RequestMac()
        let (field, _, _, _) = try await reopenedDraftWithAnotherScenePlaying(mac)
        pressDone(field, typing: "Make this one slower")
        try await waitUntil("the changed request is sent") { mac.submissions.count == 2 }
        XCTAssertEqual(mac.submissions[1].prompt, "Make this one slower")
        XCTAssertEqual(mac.submissions[1].context?.shaderID, TestCatalog.shaders[1].id)
        XCTAssertNotEqual(mac.submissions[1].id, mac.submissions[0].id)
        XCTAssertEqual(mac.captures, 2)
    }

    func testEditedDraftRefreshesAfterSceneChangeWhileDisconnected() async throws {
        try await checkEditedDraftRetry(sourceOnly: false)
    }

    func testEditedDraftRefreshesAfterSourceChangeWhileDisconnected() async throws {
        try await checkEditedDraftRetry(sourceOnly: true)
    }

    private func checkEditedDraftRetry(sourceOnly: Bool) async throws {
        let mac = try RequestMac()
        let (reopened, presenter, controller, session) = try await reopenedDraftWithAnotherScenePlaying(mac)
        mac.connected = false
        try await waitUntil("the outage is noticed") { !controller.canInput }
        pressDone(reopened, typing: "Make this one slower")
        try await waitUntil("the edited draft cannot send") { requestMessage(in: presenter).contains("isn’t connected") }
        XCTAssertEqual(mac.captures, 2)
        let current = TestCatalog.shaders[1]
        let next = sourceOnly ? ShaderDefinition(id: current.id, title: current.title, category: current.category,
            description: current.description, colors: current.colors, source: current.source + "\n// updated") : TestCatalog.initialShader
        await session.select(next).value
        try mac.play(next)
        mac.connected = true
        try await waitUntil("the Mac reconnects") { controller.canInput }
        let field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "Make this one slower")
        XCTAssertNotNil(field.inputAccessoryView)
        pressDone(field, typing: "Make this one much slower")
        try await waitUntil("the edited draft is sent") { mac.submissions.count == 2 }
        XCTAssertEqual(mac.captures, 3)
        XCTAssertEqual(mac.submissions[1].context, mac.context)
    }

    func testUnchangedDraftKeepsItsOriginalScene() async throws {
        let mac = try RequestMac()
        let (field, _, _, _) = try await reopenedDraftWithAnotherScenePlaying(mac)
        pressDone(field)
        try await waitUntil("the request is sent again") { mac.submissions.count == 2 }
        XCTAssertEqual(mac.submissions[0], mac.submissions[1])
        XCTAssertEqual(mac.captures, 1)
    }

    private func showsPhoto(_ field: UITextField) -> Bool {
        field.inputAccessoryView?.subviewsRecursive.contains { $0.accessibilityIdentifier == "request-photo" } == true
    }

    func testPhotoIsSentWithTextOrByItself() async throws {
        for (typed, prompt) in [("  ", "Create a new scene inspired by this photo."), ("Make it glow", "Make it glow")] {
            let mac = try RequestMac()
            let photo = try RequestPhoto.encode(mac.context.screenshot)
            let (presenter, controller, _) = try await requestController(mac)
            let field = try await openKeyboard(controller, in: presenter, photo: photo)
            XCTAssertTrue(showsPhoto(field))
            pressDone(field, typing: typed)
            try await waitUntil("the request is sent") { mac.submissions.count == 1 }
            XCTAssertEqual(mac.submissions[0].prompt, prompt)
            XCTAssertEqual(mac.submissions[0].photo, photo)
            XCTAssertNoThrow(try mac.submissions[0].validate())
            controller.setForeground(false)
        }
    }

    func testInterruptedPhotoRequestIsKeptUntilBackDiscardsIt() async throws {
        let mac = try RequestMac()
        let photo = try RequestPhoto.encode(mac.context.screenshot)
        let (presenter, controller, _) = try await requestController(mac)
        try await interrupt(openKeyboard(controller, in: presenter, photo: photo), typing: "", controller)
        XCTAssertTrue(requestMessage(in: presenter).contains("Your photo request is kept"))
        XCTAssertTrue(mac.submissions.isEmpty)

        var field = try await openKeyboard(controller, in: presenter)
        XCTAssertEqual(field.text, "")
        XCTAssertTrue(showsPhoto(field))
        field.delegate?.textFieldDidEndEditing?(field, reason: .cancelled)
        XCTAssertEqual(requestMessage(in: presenter), "")
        field.resignFirstResponder()

        field = try await openKeyboard(controller, in: presenter)
        XCTAssertNil(field.inputAccessoryView)
        pressDone(field, typing: "Make it warmer")
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertNil(mac.submissions[0].photo)
    }

    func testAnUnchangedPhotoRequestIsSentAgainAndANewPhotoStartsAnother() async throws {
        for replacesPhoto in [false, true] {
            let mac = try RequestMac()
            let photo = try RequestPhoto.encode(mac.context.screenshot)
            let other = try RequestPhoto.encode(RequestScreenshot.encode(pixels: Data([0, 0, 255, 255]), width: 1, height: 1, bytesPerRow: 4))
            XCTAssertNotEqual(photo, other)
            let (presenter, controller, _) = try await requestController(mac)
            mac.losesSubmissions = true
            pressDone(try await openKeyboard(controller, in: presenter, photo: photo))
            try await waitUntil("the lost request is offered again") { requestMessage(in: presenter).contains("Your photo request is kept") }
            mac.losesSubmissions = false
            try await waitUntil("the Mac reconnects") { controller.canInput }
            let field = try await openKeyboard(controller, in: presenter, photo: replacesPhoto ? other : nil)
            XCTAssertTrue(showsPhoto(field))
            pressDone(field)
            try await waitUntil("the request is sent again") { mac.submissions.count == 2 }
            XCTAssertEqual(mac.submissions[0].id == mac.submissions[1].id, !replacesPhoto)
            XCTAssertEqual(mac.submissions[1].photo, replacesPhoto ? other : photo)
            controller.setForeground(false)
        }
    }

    func testPhotoTakenDuringAnOutageIsKeptButAnOlderMacCannotUseIt() async throws {
        let mac = try RequestMac()
        let photo = try RequestPhoto.encode(mac.context.screenshot)
        let (presenter, controller, _) = try await requestController(mac)
        mac.connected = false
        try await waitUntil("the outage is noticed") { !controller.canInput }
        controller.compose(photo: photo)
        XCTAssertFalse(controller.isTyping)
        XCTAssertTrue(requestMessage(in: presenter).contains("Your photo request is kept"))
        mac.connected = true
        try await waitUntil("the Mac reconnects") { controller.canInput }
        let field = try await openKeyboard(controller, in: presenter)
        XCTAssertTrue(showsPhoto(field))
        field.delegate?.textFieldDidEndEditing?(field, reason: .cancelled)
        field.resignFirstResponder()

        var older = LocalClientState(); older.status = .connected("Older Mac"); older.requestsSupported = true
        controller.applyConnection(older)
        try await waitForNoDialog(in: presenter)
        controller.compose(photo: photo)
        XCTAssertFalse(controller.isTyping)
        XCTAssertTrue(requestMessage(in: presenter).hasPrefix("Update Holodeck on your Mac"))
        let textOnly = try await openKeyboard(controller, in: presenter)
        XCTAssertFalse(showsPhoto(textOnly), "An older Mac still accepts text")
    }

    func testKeptPhotoIsNotSentToAnOlderMac() async throws {
        let mac = try RequestMac()
        let photo = try RequestPhoto.encode(mac.context.screenshot)
        let (presenter, controller, _) = try await requestController(mac)
        try await interrupt(openKeyboard(controller, in: presenter, photo: photo), typing: "", controller)
        var state = LocalClientState(); state.status = .connected("Test Mac"); state.requestsSupported = true
        controller.applyConnection(state)
        pressDone(try await openKeyboard(controller, in: presenter))
        try await waitUntil("the problem is explained") {
            let message = requestMessage(in: presenter)
            return message.hasPrefix("Update Holodeck on your Mac") && message.contains("Your photo request is kept")
        }
        XCTAssertTrue(mac.submissions.isEmpty)

        state.photosSupported = true
        controller.applyConnection(state)
        pressDone(try await openKeyboard(controller, in: presenter))
        try await waitUntil("the request is sent") { mac.submissions.count == 1 }
        XCTAssertEqual(mac.submissions[0].photo, photo)
    }

    func testConnectedGalleryHasThreeEqualActionsWithPhotoSupport() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        let fixture = UITestConfiguration(arguments: ["--ui-test-shader-requests"], applicationID: "me.haroldmartin.Holodeck")
        let client = try XCTUnwrap(fixture.makeShaderRequestsClient())
        addTeardownBlock { await client.stop() }
        let controller = try await hostController(dependencies: {
            $0.catalogService = CatalogService(initialCatalog: TestCatalog.catalog, storage: TestCatalog.storage, enabled: false, usesLocalNetwork: true)
            $0.localCatalogClient = client
            $0.metalDevice = device
            $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
            $0.photoCamera = { FakePhotoCamera() }
        })
        await controller.shaderSelectionTask?.value
        controller.openPickerFromRemote()
        let mac: UIButton = try findView("change-mac", in: controller)
        let refresh: UIButton = try findView("check-scene-updates", in: controller)
        let create: UIButton = try findView("new-shader", in: controller)
        try await waitUntil("the Mac accepts photo requests") { create.isEnabled && create.menu != nil }
        XCTAssertEqual(mac.currentTitle, "Connected to Request Test Mac")
        XCTAssertEqual(refresh.currentTitle, "Refresh from Mac")
        XCTAssertEqual(create.currentTitle, "New Screensaver")
        controller.view.layoutIfNeeded()
        let row = try XCTUnwrap(mac.superview as? UIStackView)
        XCTAssertEqual(row.arrangedSubviews, [mac, refresh, create])
        XCTAssertGreaterThan(row.bounds.width, 0)
        for button in [mac, refresh, create] {
            XCTAssertEqual(button.bounds.width, (row.bounds.width - 2 * row.spacing) / 3, accuracy: 1)
        }
    }

    func testNewFromPhotoNeedsACameraAndAMacThatAcceptsPhotos() async throws {
        let (device, _) = try await Self.controllerPipeline.value
        for hasCamera in [false, true] {
            let controller = try await hostController(dependencies: {
                $0.metalDevice = device
                $0.shaderCompilerFactory = ShaderCompilerFactoryKey.liveValue
                $0.photoCamera = { hasCamera ? FakePhotoCamera() : nil }
            })
            let button: UIButton = try findView("new-shader", in: controller)
            var state = LocalClientState(); state.status = .connected("Test Mac"); state.requestsSupported = true
            controller.applyLocalState(state)
            XCTAssertNil(button.menu)
            state.photosSupported = true
            controller.applyLocalState(state)
            XCTAssertEqual(button.showsMenuAsPrimaryAction, hasCamera)
            XCTAssertEqual(button.menu?.children.map(\.title), hasCamera ? ["Describe with Text", "New from Photo"] : nil)
            state.photosSupported = false
            controller.applyLocalState(state)
            XCTAssertNil(button.menu)
            XCTAssertFalse(button.showsMenuAsPrimaryAction)
            XCTAssertFalse(button.isEnabled, "Requests aren't available yet")
        }
    }

    /// Shows the camera screen and collects what it returns.
    private func photoCapture(_ camera: FakePhotoCamera, clock: any Clock<Duration> = ImmediateClock()) async throws
        -> (PhotoCaptureViewController, () -> [Data?]) {
        let results = LockIsolated<[Data?]>([])
        let capture = withDependencies { $0.continuousClock = clock } operation: {
            PhotoCaptureViewController(camera: camera) { photo in results.withValue { $0.append(photo) } }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var root = try XCTUnwrap(scene.windows.first(where: \.isKeyWindow)?.rootViewController)
        while let presented = root.presentedViewController { root = presented }
        let appeared = XCTestExpectation(description: "Camera appears")
        root.present(capture, animated: false) { appeared.fulfill() }
        try await waitForExpectation(appeared)
        addTeardownBlock { @MainActor in
            let dismissed = XCTestExpectation(description: "Camera disappears")
            root.dismiss(animated: false) { dismissed.fulfill() }
            await XCTWaiter.fulfillment(of: [dismissed], timeout: 5)
        }
        return (capture, { results.value })
    }

    private func label(_ name: String, in capture: PhotoCaptureViewController) -> String? {
        capture.view.subviewsRecursive.compactMap { $0 as? UILabel }
            .first { $0.accessibilityIdentifier == "photo-capture-" + name && !$0.isHidden }?.text
    }

    private func button(_ title: String, in capture: PhotoCaptureViewController) -> UIButton? {
        capture.view.subviewsRecursive.compactMap { $0 as? UIButton }.first { !$0.isHidden && $0.title(for: .normal) == title }
    }

    private func press(_ title: String, in capture: PhotoCaptureViewController) async throws {
        try await waitUntil("\(title) appears") { button(title, in: capture) != nil }
        button(title, in: capture)?.sendActions(for: .primaryActionTriggered)
    }

    func testPhotoCaptureCountsDownThenReturnsTheReviewedPhoto() async throws {
        let camera = FakePhotoCamera(), clock = TestClock()
        let (capture, results) = try await photoCapture(camera, clock: clock)
        func takePhoto(after captures: Int) async throws {
            try await press("Take Photo", in: capture)
            for remaining in ["3", "2", "1"] {
                try await waitUntil("\(remaining) is shown") { label("countdown", in: capture) == remaining }
                XCTAssertNil(button("Take Photo", in: capture))
                XCTAssertEqual(camera.captures, captures)
                await clock.advance(by: .seconds(1))
            }
        }
        try await takePhoto(after: 0)
        try await waitUntil("the photo is reviewed") { button("Use Photo", in: capture) != nil }
        XCTAssertEqual(label("message", in: capture), "Your Mac sends this photo to Codex.")

        camera.onInterruptionChanged?(true)
        camera.onInterruptionChanged?(false)
        XCTAssertNotNil(button("Use Photo", in: capture))

        // The photo stays usable without the device that took it.
        camera.onDisconnect?()
        try await press("Retake", in: capture)
        try await takePhoto(after: 1)
        try await press("Use Photo", in: capture)
        XCTAssertEqual(camera.captures, 2)
        XCTAssertEqual(camera.stops, 1)
        XCTAssertEqual(results(), [try RequestPhoto.encode(camera.picture)])
    }

    func testPhotoSessionIsReplacedAfterClosingOrRuntimeFailure() async throws {
        let camera = ContinuityCamera()
        defer { camera.stop() }
        let first = camera.prepareSession()
        XCTAssertTrue(camera.prepareSession() === first)
        // A queued runtime error from the old session must not retire the reopened one.
        NotificationCenter.default.post(name: AVCaptureSession.runtimeErrorNotification, object: first.session)
        camera.stop()
        let reopened = camera.prepareSession()
        XCTAssertFalse(first.session === reopened.session)

        var failures = 0
        camera.onDisconnect = { failures += 1 }
        await Task.yield()
        XCTAssertEqual(failures, 0)
        XCTAssertTrue(camera.prepareSession() === reopened)
        NotificationCenter.default.post(name: AVCaptureSession.runtimeErrorNotification, object: reopened.session)
        try await waitUntil("runtime error reaches the camera") { failures == 1 }
        let retry = camera.prepareSession()
        XCTAssertFalse(retry.session === reopened.session)
        XCTAssertFalse(retry.output === reopened.output)
        XCTAssertTrue(camera.prepareSession() === retry)
    }

    func testPhotoResumeWaitsForPendingPicker() async throws {
        let camera = FakePhotoCamera()
        camera.waitForPicker = true
        let (capture, _) = try await photoCapture(camera)
        try await waitUntil("picker opens") { camera.picker != nil }
        camera.onInterruptionChanged?(true)
        camera.onInterruptionChanged?(false)
        await Task.yield()
        camera.picker?.resume()
        camera.picker = nil
        try await waitUntil("preview resumes") { button("Take Photo", in: capture) != nil }
        XCTAssertFalse(camera.overlappingStarts)
    }

    func testPhotoInterruptionResumesPreviewWithoutRestartingCountdown() async throws {
        let camera = FakePhotoCamera(), clock = TestClock()
        camera.starts = [.failure(PhotoCameraError.interrupted)]
        let (capture, _) = try await photoCapture(camera, clock: clock)
        try await waitUntil("startup is paused") { label("message", in: capture) == PhotoCameraError.interrupted.localizedDescription }
        XCTAssertNil(button("Try Again", in: capture))
        camera.onInterruptionChanged?(false)
        try await press("Take Photo", in: capture)
        try await waitUntil("countdown starts") { label("countdown", in: capture) == "3" }
        camera.onInterruptionChanged?(true)
        XCTAssertNil(label("countdown", in: capture))
        XCTAssertNil(button("Take Photo", in: capture))
        XCTAssertNil(button("Try Again", in: capture))
        camera.onInterruptionChanged?(false)
        try await waitUntil("preview returns") { button("Take Photo", in: capture) != nil }
        await clock.advance(by: .seconds(4))
        XCTAssertEqual(camera.captures, 0)

        camera.onInterruptionChanged?(true)
        camera.onDisconnect?()
        camera.onInterruptionChanged?(false)
        XCTAssertEqual(label("message", in: capture), "The camera disconnected.")
        XCTAssertNotNil(button("Try Again", in: capture))
    }

    func testPhotoCaptureExplainsProblemsAndTriesAgain() async throws {
        let camera = FakePhotoCamera()
        camera.starts = [.failure(PhotoCameraError.denied), .success(true), .success(true), .success(false)]
        camera.failsCaptures = 1
        let (capture, results) = try await photoCapture(camera)
        try await waitUntil("the denial is explained") { label("message", in: capture)?.contains("Allow it in the Apple TV’s Settings") == true }
        try await press("Try Again", in: capture)
        try await press("Take Photo", in: capture)
        try await waitUntil("the failure is explained") { label("message", in: capture) == "Couldn’t take the photo." }
        try await press("Try Again", in: capture)
        try await waitUntil("the camera is ready") { button("Take Photo", in: capture) != nil }
        camera.onDisconnect?()
        XCTAssertEqual(label("message", in: capture), "The camera disconnected.")
        XCTAssertEqual(results(), [])

        // Declining to connect a device leaves without a photo.
        try await press("Try Again", in: capture)
        try await waitUntil("the camera closes") { results() == [nil] }
        XCTAssertEqual(camera.stops, 1)
    }

    func testPhotoSurvivesADisconnectionWhileItIsPrepared() async throws {
        let camera = FakePhotoCamera()
        camera.disconnectsAfterCapture = true
        let (capture, results) = try await photoCapture(camera)
        try await press("Take Photo", in: capture)
        try await press("Use Photo", in: capture)
        XCTAssertEqual(results(), [try RequestPhoto.encode(camera.picture)])
    }

    func testKeyboardWaitsForALoadingScene() async throws {
        let mac = try RequestMac()
        let (presenter, controller, session) = try await requestController(mac)
        let selection = session.select(TestCatalog.shaders[1])
        controller.compose()
        XCTAssertFalse(controller.isTyping)
        await selection.value
        _ = try await openKeyboard(controller, in: presenter)
    }
}

@MainActor private final class FakeSunLocation: SunLocation {
    var requests = 0
    func sceneNeedsSun() { requests += 1 }
}

@MainActor private final class FakeSunManager: SunLocationManager {
    var authorizationStatus: CLAuthorizationStatus = .notDetermined
    weak var delegate: (any CLLocationManagerDelegate)?
    var desiredAccuracy: CLLocationAccuracy = 0
    var prompts = 0
    var fixes = 0
    func requestWhenInUseAuthorization() { prompts += 1 }
    func requestLocation() { fixes += 1 }
}

extension HolodeckTests {
    func testSunPermissionAndRoundedLocationAcrossLaunchAndRevocation() throws {
        let suite = "sun-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = FakeSunManager()
        var coordinates: SceneCoordinates?
        let environment = SceneEnvironment(uniforms: { .preview }, setCoordinates: { coordinates = $0 })
        let location = TVSunLocation(manager: manager, defaults: defaults, environment: environment)
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyThreeKilometers)
        XCTAssertEqual(manager.prompts, 0)
        location.sceneNeedsSun()
        location.sceneNeedsSun()
        XCTAssertEqual(manager.prompts, 1)
        XCTAssertEqual(manager.fixes, 0)
        manager.authorizationStatus = .authorizedWhenInUse
        location.authorizationChanged()
        location.sceneNeedsSun()
        XCTAssertEqual(manager.fixes, 1)
        location.locationManager(CLLocationManager(), didFailWithError: CLError(.locationUnknown))
        XCTAssertEqual(manager.fixes, 1)
        location.sceneNeedsSun()
        location.sceneNeedsSun()
        XCTAssertEqual(manager.fixes, 2)
        let fix = CLLocation(latitude: -33.867, longitude: 151.213)
        location.accept(fix)
        let rounded = SceneCoordinates(latitude: -33.9, longitude: 151.2)
        XCTAssertEqual(coordinates, rounded)
        coordinates = nil
        let next = TVSunLocation(manager: manager, defaults: defaults, environment: environment)
        XCTAssertEqual(coordinates, rounded)
        XCTAssertEqual(manager.fixes, 2)
        next.sceneNeedsSun()
        XCTAssertEqual(manager.fixes, 3)
        manager.authorizationStatus = .denied
        next.authorizationChanged()
        next.accept(fix)
        XCTAssertNil(coordinates)
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
        next.sceneNeedsSun()
        XCTAssertEqual(manager.prompts, 1)
        XCTAssertEqual(manager.fixes, 3)
        manager.authorizationStatus = .authorizedWhenInUse
        next.authorizationChanged()
        next.sceneNeedsSun()
        XCTAssertEqual(manager.fixes, 4)
    }
}
