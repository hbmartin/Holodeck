import XCTest
import MetalShaderRuntime
@testable import HolodeckCatalog
@testable import HolodeckRequestModel
@testable import HolodeckViewer
import HolodeckTestSupport

@MainActor
final class ViewerSessionTests: XCTestCase {
    private func session(_ policy: ViewerPolicy = .mac, saved: String? = "aurora") -> (ViewerSession, FakeRenderer, PreferenceRecorder) {
        let recorder = PreferenceRecorder(saved)
        let session = ViewerSession(catalogService: CatalogService.offline(initialCatalog: TestCatalog.catalog, storage: TestCatalog.storage),
                                    preferences: recorder.preferences, policy: policy)
        let renderer = FakeRenderer()
        session.attach(renderer)
        return (session, renderer, recorder)
    }
    private func settled(_ session: ViewerSession) async {
        await session.refreshTask?.value
        await session.selectionTask?.value
    }
    private func changed(_ id: String = "plasma", metadataOnly: Bool = false) -> CatalogSnapshot {
        var snapshot = TestCatalog.snapshot
        snapshot.publicationRevision = String(repeating: "c", count: 40)
        let index = snapshot.manifest.shaders.firstIndex { $0.id == id }!
        snapshot.manifest.shaders[index].name = "Updated Scene"
        if !metadataOnly {
            snapshot.sources[id]! += "\n// updated source\n"
            snapshot.manifest.shaders[index].sourceSHA256 = CatalogHash.sha256(Data(snapshot.sources[id]!.utf8))
        }
        return snapshot
    }

    func testCoalescedRefreshRetainsEveryExplicitOwnerAndResetsForNextTask() async throws {
        for multiple in [false, true] {
            let gate = RecoveryGate(), first = UUID(), second = UUID()
            let service = CatalogService(initialCatalog: TestCatalog.catalog, source: CatalogSource(kind: .standard) { _, _ in
                try await gate.wait(); throw LocalCatalogError.timeout
            }, storage: .disabled)
            let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
            let initial = session.refresh(force: true)
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await gate.hasEntered) {
                guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }; await Task.yield()
            }
            session.refresh(force: true, correlationID: first)
            session.refresh(force: true) // An anonymous owner cannot erase the identified one.
            if multiple { session.refresh(force: true, correlationID: second); session.refresh(force: true) }
            await gate.release(); await initial.value
            XCTAssertEqual(session.catalogFailure?.correlationIDs, multiple ? [first, second] : [first])
            XCTAssertEqual(session.catalogFailure?.correlationID, multiple ? nil : first)
            let prior = session.catalogFailure?.id
            await session.refresh(force: true).value
            XCTAssertEqual(session.catalogFailure?.correlationIDs, [])
            XCTAssertNotEqual(session.catalogFailure?.id, prior)
        }
    }

    func testPresentedFailureKeepsIdentityAndActionsWhenCoalescedOwnersGrow() async throws {
        for retry in [false, true] {
            let first = UUID(), second = UUID()
            let service = CatalogService(source: CatalogSource(kind: .standard) { _, _ in
                throw LocalCatalogError.timeout
            }, storage: .disabled)
            let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
            var presented: ViewerSession.Failure?
            session.onEvent = { event in
                guard case .catalogFailed = event, presented == nil else { return }
                presented = session.catalogFailure
                session.refresh(force: true, correlationID: second)
                session.refresh(force: true)
            }
            let task = session.refresh(force: true, correlationID: first)
            await task.value
            let captured = try XCTUnwrap(presented), current = try XCTUnwrap(session.catalogFailure)
            XCTAssertEqual(current.id, captured.id)
            XCTAssertEqual(current.correlationIDs, [first, second])
            session.onEvent = nil
            if retry { session.retry(captured); XCTAssertNil(session.catalogFailure); await session.refreshTask?.value }
            else { session.dismissFailure(id: captured.id); XCTAssertNil(session.catalogFailure) }
        }
    }

    func testCatalogFailureCorrelationChangesWithTheRequestingOperation() async throws {
        let service = CatalogService(initialCatalog:TestCatalog.catalog,source:CatalogSource(kind:.standard) { _, _ in throw LocalCatalogError.timeout },storage:.disabled)
        let session = ViewerSession(catalogService:service,preferences:.inMemory(),policy:.mac)
        let first = UUID(), second = UUID()
        await session.refresh(force:true,correlationID:first).value
        XCTAssertEqual(session.catalogFailure?.correlationID,first)
        let oldFailureID = session.catalogFailure?.id
        await session.refresh(force:true,correlationID:second).value
        XCTAssertEqual(session.catalogFailure?.correlationID,second)
        XCTAssertNotEqual(session.catalogFailure?.id,oldFailureID)
    }
    func testDeliveryRequiresFreshSuccessEvenWithPlayableCachedCatalog() async throws {
        let service = CatalogService(initialCatalog: TestCatalog.catalog, source: CatalogSource(kind: .standard) { _, _ in throw LocalCatalogError.timeout }, storage: .disabled)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .tv)
        do { try await session.refreshForDelivery(); XCTFail("Failed refresh was treated as fresh") }
        catch { XCTAssertFalse(error is ShaderDeliveryDefect) }
        XCTAssertEqual(session.shaders.count, TestCatalog.shaders.count)
        guard case .failed = session.refreshResult else { return XCTFail("Refresh outcome was lost") }
        let unavailable = await session.selectForDelivery(TestCatalog.initialShader)
        XCTAssertEqual(unavailable, .unavailable)
    }
    func testDeliverySelectionDistinguishesFailureAndSupersededSelection() async throws {
        let (session, renderer, _) = session(.tv)
        await settled(session)
        renderer.failNext = true
        let failed = await session.selectForDelivery(TestCatalog.shaders[1])
        guard case .temporarilyUnavailable = failed else { return XCTFail("Transient renderer failure was treated as a source defect") }
        renderer.held = true
        let selecting = Task { await session.selectForDelivery(TestCatalog.shaders[2]) }
        await renderer.waitForRequest("waves")
        session.cancelPendingSelection()
        renderer.finish("waves")
        let superseded = await selecting.value
        XCTAssertEqual(superseded, .superseded); XCTAssertNil(session.pendingSelection)
        renderer.held = false
        let activated = await session.selectForDelivery(TestCatalog.shaders[2])
        XCTAssertEqual(activated, .activated)
    }
    func testDeliveryAcceptsSuccessfulFreshUnchangedCatalog() async throws {
        let source = CatalogSource(kind: .standard) { request, _ in
            guard case .head = request else { throw CatalogError.invalidResponse }
            return try JSONEncoder().encode(CatalogHead(revision: TestCatalog.catalog.publicationRevision))
        }
        let service = CatalogService(initialCatalog: TestCatalog.catalog, source: source, storage: .disabled)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .tv)
        try await session.refreshForDelivery()
        XCTAssertEqual(session.refreshResult, .checked)
    }
    func testDeliveryRepairsKnownSourceDefectsButRetriesUnknownRendererErrors() async throws {
        let (session, renderer, _) = session(.tv)
        await settled(session)
        renderer.failure = ShaderCompilationError.missingFunction("fragmentShader")
        let sourceFailure = await session.selectForDelivery(TestCatalog.shaders[1])
        guard case .failed = sourceFailure else { return XCTFail("Known shader contract defect did not request repair") }
        renderer.failure = ShaderCompilationError.pipelineError(NSError(domain: "AGXMetalTest", code: 3, userInfo: [NSLocalizedDescriptionKey:"Fragment inputs mismatching vertex shader output types"]))
        let linkFailure = await session.selectForDelivery(TestCatalog.shaders[1])
        guard case .failed = linkFailure else { return XCTFail("Pipeline interface defect did not request repair") }
        renderer.failure = NSError(domain: "AGXMetalTest", code: 3, userInfo:[NSLocalizedDescriptionKey:"Out of memory"])
        let transient = await session.selectForDelivery(TestCatalog.shaders[1])
        guard case .temporarilyUnavailable = transient else { return XCTFail("Internal renderer failure requested repair") }
    }
    func testDismissedRecoveryErrorNeverReturnsAndSuccessfulSelectionClearsPreviousError() async throws {
        let (session, renderer, _) = session()
        renderer.failNext = true
        await settled(session)
        let startup = try XCTUnwrap(session.failure)
        session.dismissFailure(id: startup.id)
        await session.refresh().value
        XCTAssertNil(session.selectionFailure)
        XCTAssertTrue(session.requiresExplicitSelection)
        renderer.held = true
        let pending = session.select(TestCatalog.shaders[1])
        await renderer.waitForRequest("aurora")
        session.cancelPendingSelection(resumeStartup: true)
        renderer.finish("aurora")
        await pending.value
        XCTAssertNil(session.failure)
        renderer.held = false
        renderer.failNext = true
        await session.select(TestCatalog.shaders[1]).value
        let previous = try XCTUnwrap(session.failure)
        renderer.held = true
        let canceled = session.select(TestCatalog.shaders[2])
        XCTAssertNil(session.failure)
        await renderer.waitForRequest("waves")
        session.cancelPendingSelection()
        XCTAssertEqual(session.failure?.id, previous.id)
        renderer.finish("waves")
        await canceled.value
        renderer.held = false
        await session.select(TestCatalog.shaders[2]).value
        XCTAssertNil(session.selectionFailure)
        session.retry(previous)
        XCTAssertEqual(session.activeShader?.id, "waves")
        XCTAssertNil(session.pendingSelection)
    }

    func testLazyCacheRefreshWithoutRendererJoinsOnAttachmentAndNeverSignalsEmptyCache() async throws {
        let gate = PreviewRequestGate()
        let service = CatalogService(source: CatalogSource(kind: .standard) { _, _ in await gate.image("head") }, storage: TestCatalog.storage)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
        var checkedWithCache = false
        session.onEvent = { event in
            if case .catalogCacheChecked = event { checkedWithCache = session.hasCheckedCache && !session.shaders.isEmpty }
        }
        XCTAssertFalse(session.hasCheckedCache)
        let refresh = session.refresh()
        await gate.waitForRequest("head")
        XCTAssertEqual(session.shaders.count, 8)
        XCTAssertTrue(checkedWithCache)
        XCTAssertNil(session.activeShader)
        session.attach(FakeRenderer())
        await session.selectionTask?.value
        XCTAssertEqual(session.activeShader?.id, "plasma")
        let requests = await gate.requestCount
        XCTAssertEqual(requests, 1)
        await gate.complete("head", data: Data())
        await refresh.value
        session.onEvent = nil
    }

    func testRecoveryCatalogFailureKeepsBothOperationsAndRetriesDownload() async throws {
        let counter = NetworkCounter()
        let service = CatalogService(initialCatalog: TestCatalog.catalog, source: CatalogSource(kind: .standard) { _, _ in
            await counter.record(); throw CatalogError.invalidResponse
        }, storage: .disabled)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
        let renderer = FakeRenderer()
        renderer.failNext = true
        session.attach(renderer)
        await settled(session)
        let selection = try XCTUnwrap(session.selectionFailure)
        let download = try XCTUnwrap(session.catalogUpdateFailure)
        session.dismissFailure(id: selection.id)
        session.retry(download)
        await settled(session)
        XCTAssertNil(session.failure)
        XCTAssertEqual(renderer.selections.count, 1)
        let requests = await counter.count
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(session.requiresExplicitSelection)
    }

    func testMacStartsDefaultAndDoesNotPersistSelectionWhileTVRestoresAndPersists() async {
        let (mac, macRenderer, macPrefs) = session()
        await settled(mac)
        XCTAssertEqual(mac.activeShader?.id, "plasma")
        XCTAssertEqual(macRenderer.activations, ["plasma"])
        await mac.select(TestCatalog.shaders[2]).value
        XCTAssertEqual(macPrefs.id, "aurora")
        XCTAssertEqual(macPrefs.writes, 0)
        let (tv, _, tvPrefs) = session(.tv)
        await settled(tv)
        XCTAssertEqual(tv.activeShader?.id, "aurora")
        await tv.select(TestCatalog.shaders[2]).value
        XCTAssertEqual(tvPrefs.id, "waves")
        XCTAssertEqual(tvPrefs.writes, 2)
    }

    func testLatestUserSelectionWinsAndCanceledSelectionDoesNotSave() async {
        let (session, renderer, prefs) = session(.tv, saved: nil)
        await settled(session)
        renderer.held = true
        let old = session.select(TestCatalog.shaders[1])
        await renderer.waitForRequest("aurora")
        let newest = session.select(TestCatalog.shaders[2])
        await renderer.waitForRequest("waves")
        renderer.finish("waves")
        await newest.value
        renderer.finish("aurora", failing: true)
        await old.value
        XCTAssertEqual(session.activeShader?.id, "waves")
        XCTAssertNil(session.failure)
        XCTAssertEqual(prefs.id, "waves")
        let canceled = session.select(TestCatalog.shaders[3])
        await renderer.waitForRequest("kaleidoscope")
        session.cancelPendingSelection()
        renderer.finish("kaleidoscope")
        await canceled.value
        XCTAssertEqual(session.activeShader?.id, "waves")
        XCTAssertEqual(prefs.writes, 2)
    }

    func testCancelBeforeTaskStartsDoesNotActivate() async {
        let (session, renderer, _) = session()
        await settled(session)
        let task = session.select(TestCatalog.shaders[1])
        session.cancelPendingSelection()
        await task.value
        XCTAssertEqual(renderer.activations, ["plasma"])
        XCTAssertNil(session.pendingSelection)
    }

    func testChangedSourceActivatesImmediatelyAndMetadataDoesNotRestart() async {
        let (mac, renderer, _) = session()
        await settled(mac)
        var metadata = changed(metadataOnly: true)
        let discovery = SceneDiscovery(tags: ["fluid"], moods: ["energetic"], motion: "steady")
        metadata.manifest.shaders[0].discovery = discovery
        metadata.manifest.collections = [CatalogCollection(id: "featured", name: "Featured", description: "Selected scenes.", shaderIDs: ["plasma"])]
        mac.applyCatalog(try! metadata.validated())
        XCTAssertEqual(mac.activeShader?.title, "Updated Scene")
        XCTAssertEqual(mac.activeShader?.discovery, discovery)
        XCTAssertEqual(renderer.activations.count, 1)
        var revised = changed()
        revised.publicationRevision = String(repeating: "d", count: 40)
        mac.applyCatalog(try! revised.validated())
        await settled(mac)
        XCTAssertEqual(renderer.activations.count, 2)
        XCTAssertEqual(mac.activeShader?.sourceHash, try! revised.validated().shaders[0].sourceHash)
        let (tv, tvRenderer, _) = session(.tv, saved: nil)
        await settled(tv)
        tv.applyCatalog(try! revised.validated())
        await settled(tv)
        XCTAssertEqual(tvRenderer.activations.count, 1)
        XCTAssertEqual(tv.activeShader?.title, "Plasma")
    }

    func testUserSelectionSupersedesAutomaticReplacement() async {
        let (session, renderer, _) = session()
        await settled(session)
        renderer.held = true
        session.applyCatalog(try! changed().validated())
        let update = session.selectionTask!
        await renderer.waitForRequest("plasma")
        let user = session.select(TestCatalog.shaders[1])
        await renderer.waitForRequest("aurora")
        renderer.finish("aurora")
        await user.value
        renderer.finish("plasma")
        await update.value
        XCTAssertEqual(session.activeShader?.id, "aurora")
    }

    func testFailedReplacementRetainsPlaybackAndRetryRecovers() async throws {
        let (session, renderer, _) = session()
        await settled(session)
        renderer.failNext = true
        session.applyCatalog(try! changed().validated())
        await settled(session)
        XCTAssertEqual(session.activeShader?.title, "Plasma")
        let failure = try XCTUnwrap(session.failure)
        session.retry(failure)
        await settled(session)
        XCTAssertEqual(session.activeShader?.title, "Updated Scene")
        XCTAssertNil(session.failure)
    }

    func testSuccessfulAutomaticReplacementClearsOnlyItsOwnFailure() async throws {
        let (session, renderer, _) = session()
        await settled(session)
        renderer.failNext = true
        session.applyCatalog(try changed().validated())
        await settled(session)
        XCTAssertNotNil(session.selectionFailure)
        var newer = changed()
        newer.publicationRevision = String(repeating: "e", count: 40)
        session.applyCatalog(try newer.validated())
        await settled(session)
        XCTAssertNil(session.selectionFailure)
        XCTAssertEqual(session.activeShader?.title, "Updated Scene")
    }

    func testRemovedActiveSceneKeepsPlayingAndFilteringNeverSelects() async {
        let (session, renderer, _) = session()
        await settled(session)
        var snapshot = changed()
        snapshot.manifest.shaders.removeAll { $0.id == "plasma" }
        snapshot.manifest.defaultShaderID = "aurora"
        snapshot.sources.removeValue(forKey: "plasma")
        session.applyCatalog(try! snapshot.validated())
        XCTAssertEqual(session.activeShader?.id, "plasma")
        XCTAssertEqual(renderer.activations.count, 1)
        XCTAssertTrue(SceneLibrary.filter(session.shaders, query: "no such scene", favoritesOnly: false, favorites: []).isEmpty)
        XCTAssertEqual(session.activeShader?.id, "plasma")
    }

    func testFailedStartupRequiresExplicitRecoveryAcrossRefreshAndCancellation() async throws {
        let (session, renderer, prefs) = session(.tv)
        renderer.failNext = true
        await settled(session)
        XCTAssertNil(session.activeShader)
        XCTAssertTrue(session.requiresExplicitSelection)
        let failure = try XCTUnwrap(session.failure)
        session.applyCatalog(try changed("aurora").validated())
        XCTAssertEqual(session.failure?.id, failure.id)
        XCTAssertTrue(session.requiresExplicitSelection)
        XCTAssertEqual(session.startupShader?.title, "Updated Scene")
        renderer.held = true
        let selection = session.select(TestCatalog.shaders[2])
        await renderer.waitForRequest("waves")
        session.cancelPendingSelection(resumeStartup: true)
        renderer.finish("waves")
        await selection.value
        XCTAssertNil(session.pendingSelection)
        XCTAssertNil(session.activeShader)
        XCTAssertEqual(renderer.selections.count, 2, "Back must not retry the failed startup")
        XCTAssertEqual(prefs.id, "aurora")
        XCTAssertEqual(prefs.writes, 0)
        renderer.held = false
        await session.select(TestCatalog.shaders[2]).value
        XCTAssertFalse(session.requiresExplicitSelection)
        XCTAssertEqual(prefs.id, "waves")
    }

    func testRemovedStartupResumesLatestDefaultAfterUserCancellation() async throws {
        let (session, renderer, _) = session(.tv)
        renderer.held = true
        await renderer.waitForRequest("aurora")
        await session.refreshTask?.value
        let initial = session.selectionTask!
        var latest = changed()
        latest.manifest.shaders.removeAll { $0.id == "aurora" }
        latest.sources.removeValue(forKey: "aurora")
        session.applyCatalog(try latest.validated())
        let user = session.select(TestCatalog.shaders[2])
        await renderer.waitForRequest("waves")
        session.cancelPendingSelection(resumeStartup: true)
        await renderer.waitForRequest("plasma")
        XCTAssertEqual(renderer.selections.last?.source, latest.sources["plasma"])
        renderer.finish("aurora")
        renderer.finish("waves")
        renderer.finish("plasma")
        await initial.value
        await user.value
        await settled(session)
        XCTAssertEqual(session.activeShader?.source, latest.sources["plasma"])
    }

    func testExplicitStartupRetryUsesLatestDefinitionAndSavesOnlyOnSuccess() async throws {
        let (session, renderer, prefs) = session(.tv)
        renderer.failNext = true
        await settled(session)
        let failure = try XCTUnwrap(session.failure)
        let latest = changed("aurora")
        session.applyCatalog(try latest.validated())
        XCTAssertEqual(prefs.writes, 0)
        session.retry(failure)
        await settled(session)
        XCTAssertEqual(session.activeShader?.source, latest.sources["aurora"])
        XCTAssertNil(session.failure)
        XCTAssertFalse(session.requiresExplicitSelection)
        XCTAssertEqual(prefs.id, "aurora")
        XCTAssertEqual(prefs.writes, 1)
    }

    func testNewSessionReconcilesSharedCatalogAfterUnchangedThrottledAndFailedChecks() async throws {
        let latest = changed()
        let box = CatalogTestBox()
        try box.storage.write("snapshot.json", TestCatalog.data)
        var responses = ["/head": Data("{\"revision\":\"\(latest.publicationRevision)\"}".utf8),
                         "/catalog.json": try JSONEncoder().encode(latest.manifest)]
        for entry in latest.manifest.shaders { responses["/\(entry.sourcePath)"] = Data(latest.sources[entry.id]!.utf8) }
        box.setResponses(responses)
        let service = CatalogService(source: box.source, storage: box.storage, clock: box.clock)
        _ = try await service.refresh()
        for scenario in 0..<3 {
            if scenario > 0 { await box.clock.advance(by: .seconds(900)) }
            if scenario == 2 { box.setResponses([:]) }
            let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .tv)
            session.attach(FakeRenderer())
            await settled(session)
            XCTAssertEqual(session.catalog?.publicationRevision, latest.publicationRevision)
            XCTAssertEqual(session.activeShader?.title, "Updated Scene")
            if scenario == 2 { XCTAssertNotNil(session.catalogUpdateFailure); XCTAssertNil(session.failure) }
        }
    }

    func testFirstActivationDoesNotRetryFailedInitialDownload() async {
        let counter = NetworkCounter()
        let service = CatalogService(source: CatalogSource(kind: .standard) { _, _ in
            await counter.record()
            throw CatalogError.invalidResponse
        }, storage: .disabled)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .tv)
        session.attach(FakeRenderer())
        await settled(session)
        let firstFailure = session.failure?.id
        session.setActive(true)
        await settled(session)
        let initialRequests = await counter.count
        XCTAssertEqual(initialRequests, 1)
        XCTAssertEqual(session.failure?.id, firstFailure)
        session.setActive(false)
        session.setActive(true)
        await settled(session)
        let resumedRequests = await counter.count
        XCTAssertEqual(resumedRequests, 2)
    }

    func testCachedStartupActivatesBeforeTheNetworkRefreshCompletes() async {
        let gate = PreviewRequestGate()
        let service = CatalogService(source: CatalogSource(kind: .standard) { _, _ in await gate.image("head") }, storage: TestCatalog.storage)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .tv)
        session.attach(FakeRenderer())
        await gate.waitForRequest("head")
        await session.selectionTask?.value
        XCTAssertEqual(session.activeShader?.id, "plasma")
        XCTAssertTrue(session.isRefreshing)
        await gate.complete("head", data: Data("{\"revision\":\"\(TestCatalog.catalog.publicationRevision)\"}".utf8))
        await settled(session)
        XCTAssertFalse(session.isRefreshing)
    }

    func testActivityPausesRendererAndOfflineFailurePreservesCatalog() async {
        let (session, renderer, _) = session()
        await settled(session)
        session.setActive(true)
        XCTAssertTrue(renderer.isActive)
        session.setActive(false)
        XCTAssertFalse(renderer.isActive)
        let failing = ViewerSession(catalogService: CatalogService(source: CatalogSource(kind: .standard) { _, _ in throw CatalogError.invalidResponse }, storage: TestCatalog.storage),
                                    preferences: .inMemory(), policy: .mac)
        let working = FakeRenderer()
        failing.attach(working)
        await settled(failing)
        XCTAssertEqual(failing.shaders.count, 8)
        XCTAssertEqual(failing.activeShader?.id, "plasma")
        XCTAssertNil(failing.failure)
        XCTAssertNotNil(failing.catalogUpdateFailure)
    }

    func testSelectionWithoutRendererHasNoSideEffects() async {
        let session = ViewerSession(catalogService: .offline(initialCatalog: TestCatalog.catalog), preferences: .inMemory(), policy: .mac)
        let failure = ViewerSession.Failure(message: "Existing error", operation: .catalog)
        session.failure = failure
        var events = 0
        session.onEvent = { _ in events += 1 }
        await session.select(TestCatalog.initialShader).value
        XCTAssertNil(session.pendingSelection)
        XCTAssertNil(session.selectionTask)
        XCTAssertEqual(session.catalogUpdateFailure?.id, failure.id)
        XCTAssertEqual(events, 0)
        let renderer = FakeRenderer()
        session.attach(renderer)
        await settled(session)
        XCTAssertEqual(session.activeShader?.id, "plasma")
    }

    func testUserFailureSurvivesRefreshAndAutomaticSourceReplacement() async throws {
        for automaticFailure in [false, true] {
            let (session, renderer, _) = session()
            await settled(session)
            renderer.failNext = true
            await session.select(TestCatalog.shaders[1]).value
            let failure = try XCTUnwrap(session.failure)
            await session.refresh().value
            XCTAssertEqual(session.failure?.id, failure.id)
            renderer.failNext = automaticFailure
            session.applyCatalog(try changed().validated())
            await settled(session)
            XCTAssertEqual(session.failure?.id, failure.id)
            XCTAssertNil(session.pendingSelection)
            XCTAssertNotNil(session.activeShader)
        }
    }

    func testStaleDismissalAndRetryDoNotReplaceNewFailure() async throws {
        let (session, renderer, _) = session()
        await settled(session)
        renderer.failNext = true
        await session.select(TestCatalog.shaders[1]).value
        let old = try XCTUnwrap(session.failure)
        renderer.failNext = true
        await session.select(TestCatalog.shaders[2]).value
        let current = try XCTUnwrap(session.failure)
        session.dismissFailure(id: old.id)
        session.retry(old)
        XCTAssertEqual(session.failure?.id, current.id)
        XCTAssertNil(session.pendingSelection)
        session.dismissFailure(id: current.id)
        XCTAssertNil(session.failure)
    }

    func testRepeatedSelectionFailuresHaveDistinctAttemptIdentities() async throws {
        let (session, renderer, _) = session()
        await settled(session)
        renderer.failNext = true
        await session.select(TestCatalog.shaders[1]).value
        let first = try XCTUnwrap(session.selectionFailure)
        renderer.failNext = true
        await session.select(TestCatalog.shaders[1]).value
        let second = try XCTUnwrap(session.selectionFailure)
        XCTAssertEqual(second.message, first.message)
        XCTAssertNotEqual(second.id, first.id)
        session.dismissFailure(id: first.id)
        session.retry(first)
        XCTAssertEqual(session.selectionFailure?.id, second.id)
        XCTAssertNil(session.pendingSelection)
    }

    func testCachedUpdateRetryPreservesSelectionFailureAndClearsNotice() async throws {
        let box = CatalogTestBox()
        let service = CatalogService(initialCatalog: TestCatalog.catalog, source: box.source, storage: .disabled)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
        let renderer = FakeRenderer()
        session.attach(renderer)
        await settled(session)
        XCTAssertNil(session.failure)
        let notice = try XCTUnwrap(session.catalogUpdateFailure)
        renderer.failNext = true
        await session.select(TestCatalog.shaders[1]).value
        let failure = try XCTUnwrap(session.failure)
        box.setResponses(["/head": Data("{\"revision\":\"\(TestCatalog.catalog.publicationRevision)\"}".utf8)])
        session.retry(notice)
        await settled(session)
        XCTAssertNil(session.catalogUpdateFailure)
        XCTAssertEqual(session.failure?.id, failure.id)
        XCTAssertEqual(session.activeShader?.id, "plasma")
    }
}

@MainActor
private final class PreferenceRecorder {
    var id: String?
    var writes = 0
    init(_ id: String?) { self.id = id }
    var preferences: ShaderPreferences {
        ShaderPreferences(lastShaderID: { self.id }, setLastShaderID: { self.id = $0; self.writes += 1 })
    }
}

@MainActor
private final class FakeRenderer: SceneRendering {
    var activeShader: ShaderDefinition?
    var activations: [String] = []
    var selections: [ShaderDefinition] = []
    var held = false
    var failNext = false
    var failure: Error?
    var isActive = false
    private var generation = 0
    private var pending: [String: CheckedContinuation<Void, Error>] = [:]
    private var observers: [String: CheckedContinuation<Void, Never>] = [:]
    func select(_ shader: ShaderDefinition) async throws -> Bool {
        selections.append(shader)
        let request = generation
        if held {
            try await withCheckedThrowingContinuation { continuation in
                pending[shader.id] = continuation
                observers.removeValue(forKey: shader.id)?.resume()
            }
        }
        if failNext { failNext = false; throw CatalogError.invalidSource }
        if let failure { throw failure }
        guard request == generation else { return false }
        activeShader = shader
        activations.append(shader.id)
        return true
    }
    func cancelPendingSelection() { generation += 1 }
    func setActive(_ active: Bool) { isActive = active }
    func waitForRequest(_ id: String) async {
        if pending[id] != nil { return }
        await withCheckedContinuation { observers[id] = $0 }
    }
    func finish(_ id: String, failing: Bool = false) {
        let continuation = pending.removeValue(forKey: id)
        if failing { continuation?.resume(throwing: CatalogError.invalidSource) } else { continuation?.resume() }
    }
}

private actor NetworkCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

@MainActor
extension ViewerSessionTests {
    func testForcedRefreshDrainsOneFollowupAfterAnOlderPassIncludingFailure() async throws {
        for initialForce in [false, true] {
            for firstFails in [false, true] {
                let updated = changed()
                let gate = RecoveryGate()
                let source = HeldRefreshSource(old: TestCatalog.snapshot, updated: updated, gate: gate, firstFails: firstFails)
                let service = CatalogService(initialCatalog: TestCatalog.catalog, source: CatalogSource(kind: .standard) { request, limit in
                    try await source.get(request, limit: limit)
                }, storage: .disabled)
                let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
                var finishes = 0
                session.onEvent = { if case .catalogFinished = $0 { finishes += 1 } }
                let first = session.refresh(force: initialForce)
                let deadline = ContinuousClock.now + .seconds(3)
                while !(await gate.hasEntered) {
                    guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }
                    await Task.yield()
                }
                let forced = session.refresh(force: true)
                for _ in 0..<10 { session.refresh(force: true) }
                XCTAssertTrue(session.isRefreshing)
                await gate.release()
                await forced.value; await first.value
                let heads = await source.headRequests
                XCTAssertEqual(heads, 2, "Overlapping force requests should share one followup")
                XCTAssertEqual(session.catalog?.publicationRevision, updated.publicationRevision)
                XCTAssertNil(session.catalogFailure); XCTAssertFalse(session.isRefreshing)
                XCTAssertEqual(finishes, 1)
            }
        }
    }
    func testShutdownDiscardsQueuedForcedPassWithoutCancelingServiceWork() async throws {
        let gate = RecoveryGate()
        let source = HeldRefreshSource(old: TestCatalog.snapshot, updated: changed(), gate: gate, firstFails: false)
        let service = CatalogService(initialCatalog: TestCatalog.catalog, source: CatalogSource(kind: .standard) { request, limit in
            try await source.get(request, limit: limit)
        }, storage: .disabled)
        let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: .mac)
        let first = session.refresh()
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.hasEntered) {
            guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }
            await Task.yield()
        }
        session.refresh(force: true); session.shutdown(); await first.value
        XCTAssertFalse(session.isRefreshing)
        let cancelledWaiters = await service.refreshWaiterCount
        XCTAssertEqual(cancelledWaiters, 0)
        let joining = Task { try await service.refreshOutcome(force: true) }
        while await service.refreshWaiterCount != 1 {
            guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }
            await Task.yield()
        }
        await gate.release()
        _ = try await joining.value
        let heads = await source.headRequests
        XCTAssertEqual(heads, 1, "Shutdown should discard the queued viewer pass")
    }
    func testCatalogErrorContextIsPlatformSpecificAndPreservesFileDiagnostics() async throws {
        for policy in [ViewerPolicy.mac, .tv, .init(restoresLastScene: false, replacesUpdatedScene: false)] {
            let service = CatalogService(source: .unavailable, storage: .disabled)
            let session = ViewerSession(catalogService: service, preferences: .inMemory(), policy: policy)
            await session.refresh().value
            let message = try XCTUnwrap(session.catalogFailure?.message)
            switch policy.catalogErrorContext {
            case .macLibrary: XCTAssertEqual(message, "Couldn’t load scenes. Choose or reload your shader folder and try again.")
            case .tvConnection: XCTAssertEqual(message, LocalCatalogError.disconnected.localizedDescription)
            case .generic: XCTAssertEqual(message, "Couldn’t load scenes. Try again.")
            }
            let fileService = CatalogService(source: CatalogSource(kind: .standard) { _, _ in
                throw LocalCatalogError.invalidFile("index.json", "Broken file")
            }, storage: .disabled)
            let fileSession = ViewerSession(catalogService: fileService, preferences: .inMemory(), policy: policy)
            await fileSession.refresh().value
            XCTAssertEqual(fileSession.catalogFailure?.message, "index.json: Broken file")
        }
    }
}

private actor HeldRefreshSource {
    let old: CatalogSnapshot
    let updated: CatalogSnapshot
    let gate: RecoveryGate
    let firstFails: Bool
    private(set) var headRequests = 0
    init(old: CatalogSnapshot, updated: CatalogSnapshot, gate: RecoveryGate, firstFails: Bool) {
        self.old = old; self.updated = updated; self.gate = gate; self.firstFails = firstFails
    }
    func get(_ request: CatalogRequest, limit: Int) async throws -> Data {
        switch request {
        case .head:
            headRequests += 1
            let first = headRequests == 1
            let revision = first ? old.publicationRevision : updated.publicationRevision
            if first {
                try await gate.wait()
                if firstFails { throw CatalogError.invalidResponse }
            }
            return try JSONEncoder().encode(CatalogHead(revision: revision))
        case .asset(let revision, let path):
            let snapshot = revision == old.publicationRevision ? old : updated
            if path == "catalog.json" { return try JSONEncoder().encode(snapshot.manifest) }
            let id = String(path.split(separator: "/").last!.split(separator: ".")[0])
            return Data(snapshot.sources[id]!.utf8)
        }
    }
}
