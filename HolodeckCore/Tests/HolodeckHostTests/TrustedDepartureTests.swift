#if os(macOS)
import Foundation
import XCTest
import MetalShaderRuntime
@testable import HolodeckCatalog
@testable import HolodeckRequestModel
@testable import HolodeckHost
import HolodeckTestSupport

@MainActor final class TrustedDepartureTests: XCTestCase {
    private struct Fixture { let root: URL; let service: ShaderRequestService }
    private func fixture(fault: DepartureStorageFault? = nil, faultFile: String = "journal.json",
                         reconcile: @escaping @Sendable (URL) async throws -> Void = { _ in }) async throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/pr47-departure-" + UUID().uuidString)
        let service = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: root.appendingPathComponent("unused.py"), reconcileWorker: reconcile,
            beforePersistenceReplacement: { if $0.lastPathComponent == faultFile, fault?.enabled == true { throw POSIXError(.EIO) } })
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        addTeardownBlock { await service.suspend(); try? FileManager.default.removeItem(at: root) }
        return Fixture(root: root, service: service)
    }
    private func submit(_ service: ShaderRequestService, device: String = "B") async throws {
        let file = TestFixtures.url("CatalogFixture.json")!
        let shader = try JSONDecoder().decode(CatalogSnapshot.self, from: Data(contentsOf: file)).validated().initialShader
        let context = ShaderRequestContext(shader: shader,
            screenshot: try RequestScreenshot.encode(pixels: Data([128,64,32,255]), width: 1, height: 1, bytesPerRow: 4),
            animationTime: 1, width: 1920, height: 1080)
        _ = try await service.control(operation: "requestSubmit", payload: .init(request: ShaderRequest(prompt: "Handoff regression", context: context)), deviceID: device)
    }
    private func accept(_ ticket: TrustedApprovalsCoordinator.Registration) async throws -> TrustedApprovalsCoordinator.Binding {
        guard case .accepted(let binding) = try await ticket.value() else { throw ShaderRequestError.invalidRequest }
        return binding
    }
    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw ShaderRequestError.unavailable("Departure test backstop") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    @discardableResult
    private func completed<Value: Sendable>(_ body: @escaping @MainActor @Sendable () async throws -> Value) async throws -> Value {
        let result = DepartureCompletion<Value>()
        let task = Task {
            do { result.value = .success(try await body()) }
            catch { result.value = .failure(error) }
        }
        addTeardownBlock { task.cancel() }
        try await wait { result.value != nil }
        return try XCTUnwrap(result.value).get()
    }
    private func heldWrite(_ services: [ShaderRequestService], backend: TrustedBackendFixture) async throws ->
        (TrustedApprovalsCoordinator, TrustedApprovalsCoordinator.Binding, RecoveryGate, Task<TrustedApprovalsCoordinator.Approval?, Error>) {
        let gate = RecoveryGate()
        addTeardownBlock { await gate.release() }
        let authority = TrustedApprovalsCoordinator(read: { try backend.checkedRead() }, write: { try backend.write($0) }, beforeTrustedWrite: { try await gate.wait() })
        var binding: TrustedApprovalsCoordinator.Binding?
        for service in services { binding = try await accept(authority.register(TrustedOwnerRecorder().owner(service: service))) }
        let current = try XCTUnwrap(binding)
        let blocker = Task { try await authority.approve(current.permit) { .init(record: .init(id: "B", name: "B", tokenHash: "old"), token: "old", eligibility: .init()) } }
        addTeardownBlock { blocker.cancel(); await gate.release() }
        try await wait { await gate.hasEntered }
        return (authority, current, gate, blocker)
    }
    func testKnownApprovalWritePreservesPreparedDeparture() async throws {
        let a = try await fixture(), b = try await fixture(), backend = TrustedBackendFixture(nil), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let binding = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
        addTeardownBlock { gate.release() }
        let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        addTeardownBlock { ticket.completion.cancel(); gate.release() }
        try await wait { gate.entered }
        _ = try await old.approve(binding.permit) { .init(record: ApprovedTV(id: "C", name: "C", tokenHash: "new-token"), token: "new-token", eligibility: .init()) }
        XCTAssertEqual(try TrustedTVApprovals.decode(XCTUnwrap(backend.read())).approvals.first?.tokenHash, "new-token")
        gate.release(); _ = try await completed { try await self.accept(ticket) }
        try await wait { await old.observation.departures == 0 }
        let retired = await old.observation
        XCTAssertEqual(retired.targets, 1); XCTAssertEqual(backend.writes, 1)
    }
    func testActivationWaitsForInspectionAndRejectsFailedEvidence() async throws {
        for fail in [false, true] {
            let a = try await fixture(), b = try await fixture(), backend = TrustedBackendFixture(nil)
            let armed = DepartureStorageFault(), inspection = RecoveryGate()
            addTeardownBlock { await inspection.release() }
            let old = TrustedApprovalsCoordinator(read: { try backend.checkedRead() }, write: { try backend.write($0) },
                beforeTargetInspection: { id in if id == a.service.runtimeID && armed.enabled {
                    try await inspection.wait(); if fail { throw POSIXError(.EIO) }
                } })
            _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
            _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
            let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
            addTeardownBlock { gate.release() }
            let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
            addTeardownBlock { ticket.completion.cancel(); gate.release(); await inspection.release() }
            try await wait { gate.entered }; armed.enabled = true
            let recovering = Task { try await b.service.retryReconciliation() }
            addTeardownBlock { recovering.cancel(); await inspection.release() }
            try await wait { await inspection.hasEntered }
            gate.release()
            try await wait { await old.observation.departureInspectionWaiters > 0 }
            let pending = await next.observation
            XCTAssertNil(pending.acceptedGeneration); XCTAssertEqual(pending.targets, 0)
            await inspection.release()
            if fail {
                do { try await completed { try await recovering.value }; XCTFail("Failed target inspection accepted") }
                catch { XCTAssertTrue(error.localizedDescription.contains(POSIXError(.EIO).localizedDescription)) }
                do { _ = try await completed { try await ticket.value() }; XCTFail("Invalid inspection activated") }
                catch { XCTAssertTrue(error.localizedDescription.contains("inspection changed during handoff")) }
            } else {
                try await completed { try await recovering.value }; _ = try await completed { try await self.accept(ticket) }
            }
            XCTAssertEqual(backend.writes, 0); XCTAssertEqual(nextBackend.writes, 0)
        }
    }
    func testBackendInspectionFailureCannotBeOvertakenByActivation() async throws {
        let a = try await fixture(), b = try await fixture(), backend = TrustedBackendFixture(nil)
        let armed = DepartureStorageFault(), reading = RecoveryGate()
        addTeardownBlock { await reading.release() }
        let old = TrustedApprovalsCoordinator(read: { try backend.checkedRead() }, write: { try backend.write($0) },
            beforeInspectionRead: { if armed.enabled { try await reading.wait() } })
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
        addTeardownBlock { gate.release() }
        let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        addTeardownBlock { ticket.completion.cancel(); gate.release(); await reading.release() }
        try await wait { gate.entered }; armed.enabled = true
        let recovery = Task { try await b.service.retryReconciliation() }
        addTeardownBlock { recovery.cancel(); await reading.release() }
        try await wait { await reading.hasEntered }
        gate.release()
        try await wait { await old.observation.departureInspectionWaiters > 0 }
        backend.failReads(true); await reading.release()
        do { try await completed { try await recovery.value }; XCTFail("Unreadable trusted storage accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains(POSIXError(.EACCES).localizedDescription)) }
        do { _ = try await completed { try await ticket.value() }; XCTFail("Activation overtook an inconclusive backend inspection") }
        catch { XCTAssertTrue(error.localizedDescription.contains("inspection changed during handoff")) }
        XCTAssertEqual(backend.writes, 0); XCTAssertEqual(nextBackend.writes, 0)
    }
    func testDestinationInspectionMustRemainValidAfterWaitingForSource() async throws {
        for fail in [false, true] {
            let a = try await fixture(), b = try await fixture(), destination = try await fixture()
            let sourceBytes = TrustedBackendFixture(nil), armed = DepartureStorageFault(), inspection = RecoveryGate()
            addTeardownBlock { await inspection.release() }
            let old = TrustedApprovalsCoordinator(read: { try sourceBytes.checkedRead() }, write: { try sourceBytes.write($0) },
                beforeTargetInspection: { id in if id == a.service.runtimeID && armed.enabled { try await inspection.wait() } })
            _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
            let oldBinding = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
            let backend = TrustedBackendFixture(nil), next = backend.coordinator()
            _ = try await accept(next.register(TrustedOwnerRecorder().owner(service: destination.service)))
            let read = TrustedReadGate(); backend.gateReads(read)
            addTeardownBlock { read.release() }
            let ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
            addTeardownBlock { ticket.completion.cancel(); read.release(); await inspection.release() }
            try await wait { read.entered }; armed.enabled = true
            let recovering = Task { try await b.service.retryReconciliation() }
            addTeardownBlock { recovering.cancel(); await inspection.release() }
            try await wait { await inspection.hasEntered }; read.release()
            try await wait { await old.observation.departureInspectionWaiters > 0 }
            backend.gateReads(nil)
            let reads = backend.reads
            if fail {
                backend.failReads(true)
                do { try await destination.service.retryReconciliation(); XCTFail("Failed destination inspection accepted") }
                catch let error as TrustedPartialRecovery { XCTAssertTrue(error.remaining.joined().contains(POSIXError(.EACCES).localizedDescription)) }
            }
            await inspection.release(); try await completed { try await recovering.value }
            if fail {
                do { _ = try await completed { try await ticket.value() }; XCTFail("Invalidated destination accepted") }
                catch let error as POSIXError { XCTAssertEqual(error.code, .EACCES) }
                XCTAssertTrue(oldBinding.permit.isCurrent)
                XCTAssertGreaterThan(backend.reads, reads)
            } else {
                _ = try await completed { try await self.accept(ticket) }
                XCTAssertEqual(backend.reads, reads, "Valid destination evidence must not add another read")
            }
            XCTAssertEqual(backend.writes, 0)
        }
    }
    func testReplacementRetryRepairsOriginalStorageFaultAndSharesExactTicket() async throws {
        let fault = DepartureStorageFault(), repairing = DepartureStorageFault(), gate = RecoveryGate()
        let a = try await fixture(fault: fault, faultFile: "preferences.json", reconcile: { _ in if repairing.enabled { try await gate.wait() } })
        let b = try await fixture(), c = try await fixture(), backend = TrustedBackendFixture(nil), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let departure = try await old.prepareDeparture(a.service, ticket: UUID())
        // Defensive injection: no normal producer of this exceptional state is claimed.
        try departure.activate {}; await old.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        fault.enabled = true
        do { try await a.service.disable(); XCTFail("Failed preferences write accepted") } catch is RequestPersistence.Fault {}
        fault.enabled = false
        for replacement in [b.service, c.service] {
            do { _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: replacement))); XCTFail("Departure recovery ignored") }
            catch let error as TrustedDepartureRecoveryError { XCTAssertEqual(error.diagnosticID, departure.id) }
        }
        let phases = await a.service.localRecoveryPhaseCount
        repairing.enabled = true
        let first = Task { try await b.service.retryReconciliation() }
        addTeardownBlock { first.cancel(); await gate.release() }
        try await wait { await gate.hasEntered }
        let second = Task { try await c.service.retryReconciliation() }
        addTeardownBlock { second.cancel(); await gate.release() }
        try await wait { await old.observation.departureRecoveryParticipants == 2 }
        await gate.release(); try await completed { try await first.value }; try await completed { try await second.value }
        let after = await a.service.localRecoveryPhaseCount
        XCTAssertEqual(after, phases + 1)
        let statuses = await b.service.recoveryStatuses(), original = await a.service.configurationValue()
        XCTAssertFalse(statuses.contains { $0.id == departure.id }); XCTAssertTrue(original.enabled)
        XCTAssertEqual(backend.writes, 0)
    }
    func testExceptionalUnverifiableObligationsFailBeforeOriginalRepair() async throws {
        let a = try await fixture(), backend = TrustedBackendFixture(nil), authority = backend.coordinator()
        _ = try await accept(authority.register(TrustedOwnerRecorder().owner(service: a.service, beforeReplay: { _ in throw POSIXError(.EIO) })))
        let departure = try await authority.prepareDeparture(a.service, ticket: UUID())
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "B")
        try backend.write(TrustedTVApprovals(revocations: [intent]).encoded())
        do { try await a.service.retryReconciliation(); XCTFail("Injected replay failure ignored") }
        catch { XCTAssertTrue(error.localizedDescription.contains(POSIXError(.EIO).localizedDescription)) }
        do { try departure.activate {}; XCTFail("Real obligations allowed activation") }
        catch { XCTAssertTrue(error.localizedDescription.contains("inspection changed during handoff")) }
        // Deliberately violate the prepared-evidence invariant to cover the
        // defensive endpoint. No production producer is asserted.
        departure.prepared(.init(baseline: 0, registration: departure.registrationID, obligations: []))
        try departure.activate {}; await authority.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        let phases = await a.service.localRecoveryPhaseCount, reads = backend.reads, retained = backend.read()
        do { try await completed { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }; XCTFail("Retired receipts accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("unverifiable cancellation receipts")); XCTAssertTrue(error.localizedDescription.contains(departure.id.uuidString)) }
        let after = await a.service.localRecoveryPhaseCount
        XCTAssertEqual(after, phases); XCTAssertEqual(backend.reads, reads); XCTAssertEqual(backend.read(), retained)
    }
    func testCleanExceptionalDepartureReusesVerifiedMetadataAndInspection() async throws {
        let a = try await fixture(), backend = TrustedBackendFixture(nil), authority = backend.coordinator()
        _ = try await accept(authority.register(TrustedOwnerRecorder().owner(service: a.service)))
        try await a.service.retryReconciliation()
        let departure = try await authority.prepareDeparture(a.service, ticket: UUID())
        // Defensive injection, not a normal producer of exceptional departure state.
        try departure.activate {}; await authority.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        let phases = await a.service.localRecoveryPhaseCount, reads = backend.reads
        let committed = try await completed { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }
        XCTAssertTrue(committed)
        let after = await a.service.localRecoveryPhaseCount, observation = await authority.observation
        XCTAssertEqual(after, phases); XCTAssertEqual(backend.reads, reads)
        XCTAssertEqual(observation.targets, 0); XCTAssertEqual(observation.recoverySubscriptions, 0)
    }

    func testRetryDoesNotInvalidateAnAdmittedDepartureInspection() async throws {
        let a = try await fixture(), gate = RecoveryGate()
        let authority = TrustedApprovalsCoordinator(read: { nil }, write: { _ in },
            beforeDepartureRetirementAdmission: { _ in try await gate.wait() })
        _ = try await accept(authority.register(TrustedOwnerRecorder().owner(service: a.service)))
        try await a.service.retryReconciliation()
        let departure = try await authority.prepareDeparture(a.service, ticket: UUID())
        try departure.activate {}; await authority.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        let retiring = Task { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }
        addTeardownBlock { retiring.cancel(); await gate.release() }
        try await wait { await gate.hasEntered }
        let generation = await a.service.localRecoveryPhaseCount
        let retry = Task { try await a.service.retryReconciliation(replayTrusted: false) }
        addTeardownBlock { retry.cancel() }
        try await wait { await a.service.explicitLocalRecoveryRequested }
        retry.cancel()
        do { try await retry.value; XCTFail("Cancelled retry succeeded") } catch is CancellationError {}
        let stillCurrent = await a.service.localRecoveryPhaseCount
        XCTAssertEqual(stillCurrent, generation)
        await gate.release()
        let retired = try await completed { try await retiring.value }
        XCTAssertTrue(retired)
    }

    func testCleanExceptionalDepartureRetiresDuringHealthyAdmittedWork() async throws {
        let a = try await fixture(); try await submit(a.service)
        let jobs = await a.service.allJobs(), job = a.root.appendingPathComponent(try XCTUnwrap(jobs.first?.id).uuidString)
        let script = a.root.appendingPathComponent("unused.py")
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3]);(job/'started').touch()
        while not (job/'release').exists():time.sleep(.005)
        print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        addTeardownBlock { try? Data().write(to: job.appendingPathComponent("release")) }
        try await a.service.retryReconciliation()
        let backend = TrustedBackendFixture(nil), authority = backend.coordinator()
        _ = try await accept(authority.register(TrustedOwnerRecorder().owner(service: a.service)))
        await a.service.activateScheduling(); await a.service.resume()
        try await wait { FileManager.default.fileExists(atPath: job.appendingPathComponent("started").path) }
        let departure = try await authority.prepareDeparture(a.service, ticket: UUID())
        // Defensive injection while the accepted work and ownership remain intact.
        try departure.activate {}; await authority.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        let phases = await a.service.localRecoveryPhaseCount
        try await completed { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }
        let after = await a.service.localRecoveryPhaseCount, observation = await authority.observation, active = await a.service.allJobs()
        XCTAssertEqual(after, phases); XCTAssertEqual(observation.targets, 0)
        XCTAssertEqual(active.first?.stage, .implementing)
        try Data().write(to: job.appendingPathComponent("release"))
        try await wait { await a.service.allJobs().first?.stage == .awaitingClarification }
    }
    func testCancelledDepartureQueuesIndependentSuccessorUntilPhysicalSettlement() async throws {
        let fault = DepartureStorageFault(), armed = DepartureStorageFault(), settling = DepartureSettlementGate()
        let a = try await fixture(fault: fault, faultFile: "preferences.json", reconcile: { _ in if armed.enabled { await settling.wait() } })
        let backend = TrustedBackendFixture(nil), authority = backend.coordinator()
        _ = try await accept(authority.register(TrustedOwnerRecorder().owner(service: a.service)))
        let departure = try await authority.prepareDeparture(a.service, ticket: UUID())
        // Defensive injection ensures real original-target metadata repair is required.
        try departure.activate {}; await authority.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        fault.enabled = true
        do { try await a.service.disable(); XCTFail("Storage fault ignored") } catch is RequestPersistence.Fault {}
        fault.enabled = false; armed.enabled = true
        let first = Task { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }
        addTeardownBlock { first.cancel(); await settling.release() }
        try await wait { await settling.entered }; first.cancel()
        do { try await first.value; XCTFail("Cancelled participant succeeded") } catch is CancellationError {}
        let phases = await a.service.localRecoveryPhaseCount
        let second = Task { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }
        let cancelled = Task { try await authority.recoverDeparture(serviceID: a.service.runtimeID, ticket: departure.id) }
        addTeardownBlock { second.cancel(); cancelled.cancel(); await settling.release() }
        try await wait { await authority.observation.departureRecoverySuccessors == 2 }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled successor succeeded") } catch is CancellationError {}
        try await wait { await authority.observation.departureRecoverySuccessors == 1 }
        let held = await a.service.localRecoveryPhaseCount; XCTAssertEqual(held, phases)
        armed.enabled = false; await settling.release()
        try await completed { try await second.value }
        let done = await authority.observation
        XCTAssertEqual(done.targets, 0); XCTAssertEqual(done.departureRecoveryParticipants, 0)
        XCTAssertEqual(done.departureRecoverySuccessors, 0)
    }
    func testDepartureRetirementRejectsAChangedGeneration() async throws {
        let a = try await fixture()
        try await a.service.retryReconciliation()
        let receipt = await a.service.departureRetirementAssessment()
        let captured = try XCTUnwrap(receipt)
        try await a.service.retryReconciliation()
        let current = await a.service.validateDepartureRetirement(captured)
        XCTAssertFalse(current)
    }
    func testMovedSoleTargetUsesExactOldAuthorityRecoveryEndpoint() async throws {
        let a = try await fixture(), backend = TrustedBackendFixture(nil), old = backend.coordinator(), next = TrustedBackendFixture(nil).coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let prepared = try await a.service.prepareTrustedAuthority(id: next.id)
        let transfer = try XCTUnwrap(prepared)
        // Inject the exceptional path after a real binding switch. No normal
        // producer of post-activation obligations is claimed by this regression.
        _ = try await a.service.installTrustedAuthority(transfer, id: next.id, intents: [], revision: .init(coordinator: next.id, sequence: 0), coordinator: { _ in })
        await old.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: transfer.id)
        await a.service.finishTrustedAuthority(transfer, authority: next)
        // Complete the destination's real target registration before asking it
        // to publish a recovery fence for the newly installed binding.
        _ = try await accept(next.register(TrustedOwnerRecorder().owner(service: a.service)))
        let pending = await a.service.recoveryStatuses()
        XCTAssertTrue(pending.contains { $0.id == transfer.id })
        try await a.service.retryReconciliation()
        let recovered = await old.observation, statuses = await a.service.recoveryStatuses()
        XCTAssertEqual(recovered.targets, 0); XCTAssertEqual(recovered.recoverySubscriptions, 0)
        XCTAssertFalse(statuses.contains { $0.id == transfer.id })
        let committedAgain = try await old.recoverDeparture(serviceID: a.service.runtimeID, ticket: transfer.id)
        XCTAssertFalse(committedAgain)
        XCTAssertEqual(backend.writes, 0)
    }
    func testBlockedRegistrationReceivesAuthorityRecoveryWithoutAcceptedBinding() async throws {
        let a = try await fixture(), b = try await fixture(), backend = TrustedBackendFixture(nil), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let departure = try await old.prepareDeparture(a.service, ticket: UUID())
        try departure.activate {}; await old.retainDepartureRecovery(serviceID: a.service.runtimeID, ticket: departure.id)
        do { _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service))); XCTFail("Exceptional recovery ignored") }
        catch let error as TrustedDepartureRecoveryError { XCTAssertEqual(error.diagnosticID, departure.id) }
        let statuses = await b.service.recoveryStatuses()
        XCTAssertTrue(statuses.contains { $0.id == departure.id })
        XCTAssertEqual(statuses.first { $0.id == departure.id }?.journal, a.root)
        XCTAssertNotEqual(statuses.first { $0.id == departure.id }?.journal, b.root)
        try await b.service.retryReconciliation()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        let recovered = await b.service.recoveryStatuses(); XCTAssertFalse(recovered.contains { $0.id == departure.id })
    }
    func testQueuedRevocationUsesTargetsAfterSuccessfulAndCancelledHandoff() async throws {
        for cancel in [false, true] {
            let a = try await fixture(), b = try await fixture(); try await submit(a.service); try await submit(b.service)
            let bytes = try TrustedTVApprovals(approvals: [ApprovedTV(id: "B", name: "B", tokenHash: "old")]).encoded()
            let backend = TrustedBackendFixture(bytes), old = backend.coordinator()
            _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
            let binding = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
            let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
            addTeardownBlock { gate.release() }
            let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
            try await wait { gate.entered }
            let revoking = Task { try await old.revoke("B", permit: binding.permit) { _ in } }
            addTeardownBlock { revoking.cancel(); gate.release(); _ = try? await revoking.value }
            try await wait { (try? backend.read().map(TrustedTVApprovals.decode)?.approvals.isEmpty) == true }
            let reads = backend.reads, started = ProcessInfo.processInfo.systemUptime
            let queries = ProcessInfo.processInfo.environment["HOLODECK_TRUSTED_PROFILE"] == "1" ? 128 : 4
            for _ in 0..<queries {
                let reply = try await b.service.control(operation: "requestStatus", payload: .init(), deviceID: "unrelated")
                XCTAssertTrue(reply.enabled)
            }
            XCTAssertEqual(backend.reads, reads)
            let waiting = await old.observation
            XCTAssertFalse(ticket.completion.hasStarted)
            if queries == 128 { print("HANDOFF_PROFILE queries=\(queries) elapsed=\(ProcessInfo.processInfo.systemUptime - started) trustedWrites=\(backend.writes) encodings=\(waiting.encodings)") }
            if cancel { ticket.completion.cancel() }
            gate.release()
            if cancel { do { _ = try await ticket.value(); XCTFail("Cancelled transfer activated") } catch is CancellationError {} }
            else { _ = try await accept(ticket) }
            try await revoking.value
            let first = await a.service.allJobs(), second = await b.service.allJobs()
            XCTAssertEqual(first.first?.stage, .cancelled)
            XCTAssertEqual(second.first?.stage, .cancelled)
            let stored = try TrustedTVApprovals.decode(XCTUnwrap(backend.read()))
            XCTAssertTrue(stored.approvals.isEmpty); XCTAssertTrue(stored.revocations.isEmpty)
            XCTAssertEqual(backend.writes, 2)
            try await wait { await old.observation.departures == 0 }
            let final = await old.observation; XCTAssertEqual(final.queuedRevocations, 0); XCTAssertEqual(final.departures, 0)
        }
    }
    func testDuplicateQueuedRevocationsHaveIndependentCancellationAndOneWritePair() async throws {
        let a = try await fixture(), b = try await fixture()
        let backend = TrustedBackendFixture(try TrustedTVApprovals(approvals: [.init(id: "B", name: "B", tokenHash: "old")]).encoded())
        let (old, binding, gate, blocker) = try await heldWrite([a.service, b.service], backend: backend)
        let first = Task { try await old.revoke("B", permit: binding.permit) { _ in } }
        let cancelled = Task { try await old.revoke("B", permit: binding.permit) { _ in } }
        let second = Task { try await old.revoke("B", permit: binding.permit) { _ in } }
        addTeardownBlock { first.cancel(); second.cancel(); cancelled.cancel(); await gate.release() }
        try await wait { await old.observation.queuedRevocations == 3 }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled waiter executed") } catch is CancellationError {}
        try await wait { await old.observation.queuedRevocations == 2 }
        XCTAssertEqual(backend.writes, 0)
        await gate.release(); _ = try await blocker.value; try await first.value; try await second.value
        XCTAssertEqual(backend.writes, 3) // One fixture approval and one exact revocation/removal pair.
        let final = await old.observation; XCTAssertEqual(final.encodings, 3); XCTAssertEqual(final.queuedRevocations, 0)
    }
    func testCancelledDepartureCannotClearFailedInspectionUsingCachedEnvelope() async throws {
        let a = try await fixture(), b = try await fixture(), backend = TrustedBackendFixture(nil), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
        addTeardownBlock { gate.release() }
        let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        try await wait { gate.entered }; backend.failReads(true)
        do { try await b.service.retryReconciliation(); XCTFail("Failed trusted read accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains(POSIXError(.EACCES).localizedDescription)) }
        ticket.completion.cancel(); gate.release()
        do { _ = try await ticket.value(); XCTFail("Cancelled transfer accepted") } catch is CancellationError {}
        try await wait { await next.observation.preparingGeneration == nil }
        let reply = try await a.service.control(operation: "requestStatus", payload: .init(), deviceID: "B")
        XCTAssertFalse(reply.enabled); XCTAssertTrue(reply.message.contains("inspection")); XCTAssertTrue(reply.message.contains(POSIXError(.EACCES).localizedDescription))
        backend.failReads(false); try await a.service.retryReconciliation()
        let recovered = try await a.service.control(operation: "requestStatus", payload: .init(), deviceID: "B")
        XCTAssertTrue(recovered.enabled)
    }
    func testUnchangedTrustedInspectionPreservesPreparedDeparture() async throws {
        let a = try await fixture(), b = try await fixture(), backend = TrustedBackendFixture(nil), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
        addTeardownBlock { gate.release() }
        let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        try await wait { gate.entered }
        let before = backend.reads
        try await b.service.retryReconciliation()
        XCTAssertEqual(backend.reads, before + 1)
        gate.release(); _ = try await accept(ticket)
        try await wait { await old.observation.departures == 0 }
        let obsolete = await old.observation, current = await next.observation
        XCTAssertEqual(obsolete.targets, 1); XCTAssertEqual(current.targets, 1)
        XCTAssertEqual(backend.writes, 0); XCTAssertEqual(nextBackend.writes, 0)
    }
    func testExceptionalActivatedDepartureClosesAdmissionButRetainsRecovery() async throws {
        let fixture = try await fixture()
        let bytes = try TrustedTVApprovals(approvals: [ApprovedTV(id: "B", name: "B", tokenHash: "old")]).encoded()
        let backend = TrustedBackendFixture(bytes), authority = backend.coordinator()
        let binding = try await accept(authority.register(TrustedOwnerRecorder().owner(service: fixture.service)))
        let departure = try await authority.prepareDeparture(fixture.service, ticket: UUID())
        // Defensive invariant injection, not a reproduced production producer of
        // post-activation obligations. The actual binding is deliberately intact.
        try departure.activate {}
        await authority.retainDepartureRecovery(serviceID: fixture.service.runtimeID, ticket: departure.id)
        let closed = await authority.observation; XCTAssertEqual(closed.departures, 0)
        do { try await authority.revoke("B", permit: binding.permit) { _ in }; XCTFail("Recovery blocker ignored") }
        catch { XCTAssertTrue(error.localizedDescription.contains("receipt recovery")); XCTAssertTrue(error.localizedDescription.contains(departure.id.uuidString)) }
        XCTAssertEqual(backend.read(), bytes); XCTAssertEqual(backend.writes, 0)
        try await fixture.service.retryReconciliation()
        let settled = await authority.observation; XCTAssertEqual(settled.targets, 0); XCTAssertEqual(settled.recoverySubscriptions, 0)
        try await authority.revoke("B", permit: binding.permit) { _ in }
        XCTAssertEqual(backend.writes, 1) // No remaining request target requires a removal write.
    }
    func testFreshInspectionInvalidatesPreparedDepartureAndRetainsNewObligations() async throws {
        let a = try await fixture(), b = try await fixture(); try await submit(a.service); try await submit(b.service)
        let backend = TrustedBackendFixture(nil), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let prior = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        let nextBackend = TrustedBackendFixture(nil), gate = TrustedReadGate(); nextBackend.gateReads(gate)
        addTeardownBlock { gate.release() }
        let next = nextBackend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        try await wait { gate.entered }
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "B")
        try backend.write(TrustedTVApprovals(revocations: [intent]).encoded())
        try await b.service.retryReconciliation()
        let first = await a.service.allJobs(), second = await b.service.allJobs()
        XCTAssertEqual(first.first?.stage, .cancelled); XCTAssertEqual(second.first?.stage, .cancelled)
        gate.release()
        do { _ = try await ticket.value(); XCTFail("Invalidated departure activated") }
        catch { XCTAssertTrue(error.localizedDescription.contains("inspection changed during handoff")) }
        XCTAssertTrue(prior.permit.isCurrent)
        let final = await old.observation; XCTAssertEqual(final.departures, 0); XCTAssertEqual(final.obligations, 0)
    }
    func testCancelledTransferWakesEligibleQueueWithoutAnotherClientMutation() async throws {
        let a = try await fixture(); try await submit(a.service)
        let jobs = await a.service.allJobs()
        let job = a.root.appendingPathComponent(try XCTUnwrap(jobs.first?.id).uuidString)
        let script = a.root.appendingPathComponent("unused.py")
        try """
        import json,sys,time
        from pathlib import Path
        job=Path(sys.argv[3]);(job/'started').touch()
        while not (job/'release').exists():time.sleep(.005)
        print(json.dumps(dict(event='clarification',question='Choose',options=['A','B'])),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        try await a.service.retryReconciliation() // Complete startup before the fence can mask a wakeup.
        let old = TrustedBackendFixture(nil).coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        let backend = TrustedBackendFixture(nil), gate = TrustedReadGate(); backend.gateReads(gate)
        addTeardownBlock { gate.release(); try? Data().write(to: job.appendingPathComponent("release")) }
        let next = backend.coordinator(), ticket = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        try await wait { gate.entered }; await a.service.activateScheduling(); await a.service.resume()
        let waiting = await a.service.allJobs(); XCTAssertEqual(waiting.first?.stage, .queued)
        ticket.completion.cancel(); gate.release()
        do { _ = try await ticket.value(); XCTFail("Cancelled handoff activated") } catch is CancellationError {}
        try await wait { FileManager.default.fileExists(atPath: job.appendingPathComponent("started").path) }
        try Data().write(to: job.appendingPathComponent("release")); await a.service.suspend()
    }
    func testPreparingCrossAuthorityRegistrationReturnsSupersededInsteadOfCancellation() async throws {
        let fixture = try await fixture(), old = TrustedBackendFixture(nil).coordinator()
        let prior = try await accept(old.register(TrustedOwnerRecorder().owner(service: fixture.service)))
        let backend = TrustedBackendFixture(nil), gate = TrustedReadGate(); backend.gateReads(gate)
        addTeardownBlock { gate.release() }
        let next = backend.coordinator(), first = try await next.register(TrustedOwnerRecorder().owner(service: fixture.service))
        try await wait { gate.entered }
        let latest = try await Task(priority: .background) { try await next.register(TrustedOwnerRecorder().owner()) }.value
        let admitted = await next.observation
        XCTAssertEqual(admitted.requestedGeneration, latest.generation)
        XCTAssertTrue([admitted.queuedGeneration, admitted.preparingGeneration, admitted.acceptedGeneration].contains(latest.generation))
        gate.release()
        guard case .superseded = try await first.value() else { return XCTFail("Older preparation activated") }
        _ = try await accept(latest)
        let previous = await old.observation; XCTAssertEqual(previous.departures, 0); XCTAssertTrue(prior.permit.isCurrent)
    }
    func testTransferredServiceCannotRepinItsOldAuthorityOnALaterFault() async throws {
        let fault = DepartureStorageFault(), fixture = try await fixture(fault: fault)
        let old = TrustedBackendFixture(nil).coordinator(), next = TrustedBackendFixture(nil).coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: fixture.service)))
        _ = try await accept(next.register(TrustedOwnerRecorder().owner(service: fixture.service)))
        try await wait { await old.observation.departures == 0 }
        fault.enabled = true
        do { try await submit(fixture.service); XCTFail("Fixture storage fault missing") } catch is RequestPersistence.Fault {}
        try await wait { await next.observation.recoveryPins == 1 }
        let obsolete = await old.observation
        XCTAssertEqual(obsolete.targets, 0); XCTAssertEqual(obsolete.recoverySubscriptions, 0); XCTAssertEqual(obsolete.recoveryPins, 0)
        let current = await next.observation; XCTAssertEqual(current.recoverySubscriptions, 1)
    }
    func testAbandonedDepartureCanBeClosedByIdentityWithoutItsService() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/pr47-abandon-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var service: ShaderRequestService? = ShaderRequestService(catalog: DirectoryCatalog(directory: root.appendingPathComponent("catalog")),
            directory: root, workerScript: root.appendingPathComponent("unused.py"), reconcileWorker: { _ in })
        let weakService = WeakRequestService(service), authority = TrustedBackendFixture(nil).coordinator()
        let departure: TrustedAuthorityDeparture
        do {
            let target = try XCTUnwrap(service)
            await target.suspend(); try await target.initialize(configuration: .init(repository: root.path))
            _ = try await accept(authority.register(TrustedOwnerRecorder().owner(service: target)))
            departure = try await authority.prepareDeparture(target, ticket: UUID())
        }
        service = nil
        try await wait { weakService.value == nil }
        await authority.cancelDeparture(serviceID: departure.serviceID, ticket: departure.id)
        let retired = await authority.observation
        XCTAssertEqual(retired.departures, 0); XCTAssertEqual(retired.recoveryPins, 0); XCTAssertEqual(retired.recoverySubscriptions, 0)
    }
    func testAllCancelledQueuedRevocationsPreserveApprovalsAndAddNoWrites() async throws {
        let fixture = try await fixture(), backend = TrustedBackendFixture(try TrustedTVApprovals(approvals: [.init(id: "B", name: "B", tokenHash: "old")]).encoded())
        let (old, binding, gate, blocker) = try await heldWrite([fixture.service], backend: backend)
        let retained = backend.read()
        let calls = (0..<2).map { _ in Task { try await old.revoke("B", permit: binding.permit) { _ in } } }
        addTeardownBlock { calls.forEach { $0.cancel() }; await gate.release() }
        try await wait { await old.observation.queuedRevocations == 2 }
        for call in calls { call.cancel(); do { try await call.value; XCTFail("Cancelled revocation ran") } catch is CancellationError {} }
        try await wait { await old.observation.queuedRevocations == 0 }
        XCTAssertEqual(backend.read(), retained); XCTAssertEqual(backend.writes, 0)
        await gate.release(); _ = try await blocker.value
        XCTAssertEqual(backend.writes, 1)
        let envelope = try TrustedTVApprovals.decode(XCTUnwrap(backend.read()))
        XCTAssertEqual(envelope.approvals.map(\.id), ["B"]); XCTAssertTrue(envelope.revocations.isEmpty)
        let final = await old.observation; XCTAssertEqual(final.encodings, 1)
    }
    func testRetiredQueuedCallerEncodesNothingAfterAdmissionSettles() async throws {
        let fixture = try await fixture(), backend = TrustedBackendFixture(try TrustedTVApprovals(approvals: [.init(id: "B", name: "B", tokenHash: "old")]).encoded())
        let (old, binding, gate, blocker) = try await heldWrite([fixture.service], backend: backend)
        let revoking = Task { try await old.revoke("B", permit: binding.permit) { _ in } }
        addTeardownBlock { revoking.cancel(); await gate.release() }
        try await wait { await old.observation.queuedRevocations == 1 }
        // Transport shutdown invalidates this permit synchronously, even while
        // an already-admitted trusted write finishes its actual outcome.
        binding.permit.invalidate(); binding.permit.lifetime.invalidate()
        await gate.release(); _ = try await blocker.value
        do { try await revoking.value; XCTFail("Retired queued caller wrote approvals") }
        catch { XCTAssertTrue(error.localizedDescription.contains("replaced")) }
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: fixture.service)))
        XCTAssertEqual(backend.writes, 1)
        let final = await old.observation; XCTAssertEqual(final.encodings, 1)
        XCTAssertTrue(try TrustedTVApprovals.decode(XCTUnwrap(backend.read())).revocations.isEmpty)
    }
    func testWaitingRevocationIsAdmittedBeforeALaterDeparture() async throws {
        let a = try await fixture(), b = try await fixture(), c = try await fixture(); try await submit(b.service)
        let backend = TrustedBackendFixture(try TrustedTVApprovals(approvals: [ApprovedTV(id: "B", name: "B", tokenHash: "old")]).encoded()), old = backend.coordinator()
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service)))
        _ = try await accept(old.register(TrustedOwnerRecorder().owner(service: b.service)))
        let binding = try await accept(old.register(TrustedOwnerRecorder().owner(service: c.service)))
        let firstBackend = TrustedBackendFixture(nil), firstGate = TrustedReadGate(); firstBackend.gateReads(firstGate)
        let secondBackend = TrustedBackendFixture(nil), secondGate = TrustedReadGate(); secondBackend.gateReads(secondGate)
        let commit = RecoveryGate()
        addTeardownBlock { firstGate.release(); secondGate.release(); await commit.release() }
        let first = firstBackend.coordinator(), second = secondBackend.coordinator()
        let one = try await first.register(TrustedOwnerRecorder().owner(service: a.service)); try await wait { firstGate.entered }
        let revoking = Task { try await old.revoke("B", permit: binding.permit) { _ in try await commit.wait() } }
        addTeardownBlock { revoking.cancel(); firstGate.release(); secondGate.release(); await commit.release(); _ = try? await revoking.value }
        try await wait { await commit.hasEntered }
        let two = try await second.register(TrustedOwnerRecorder().owner(service: b.service))
        try await wait { (try? await b.service.control(operation: "requestStatus", payload: .init(), deviceID: "B"))?.message.contains("handoff is pending") == true }
        firstGate.release()
        try await wait { await commit.hasEntered }
        let admitted = await old.observation
        XCTAssertEqual(admitted.departures, 0); XCTAssertFalse(secondGate.entered); XCTAssertEqual(backend.writes, 0)
        await commit.release(); try await revoking.value
        _ = try await accept(one)
        try await wait { secondGate.entered }; secondGate.release(); _ = try await accept(two)
        let cancelled = await b.service.allJobs(); XCTAssertEqual(cancelled.first?.stage, .cancelled)
        XCTAssertEqual(backend.writes, 2)
    }
    func testOpposingTransfersAndPendingReplacementsCannotBlockDepartureCleanup() async throws {
        let a = try await fixture(), b = try await fixture(), replay = RecoveryGate(), read = TrustedReadGate()
        let intent = RequestRevocationIntent(operationID: UUID(), deviceID: "B")
        let oldBackend = TrustedBackendFixture(try TrustedTVApprovals(revocations: [intent]).encoded()), old = oldBackend.coordinator()
        let next = TrustedBackendFixture(nil).coordinator()
        let oldBinding = try await accept(old.register(TrustedOwnerRecorder().owner(service: a.service, beforeReplay: { _ in try await replay.wait() })))
        let nextBinding = try await accept(next.register(TrustedOwnerRecorder().owner(service: b.service)))
        addTeardownBlock { read.release(); await replay.release() }
        let movingA = try await next.register(TrustedOwnerRecorder().owner(service: a.service))
        addTeardownBlock { movingA.completion.cancel(); read.release(); await replay.release() }
        try await wait { await replay.hasEntered }
        let latestNext = try await next.register(TrustedOwnerRecorder().owner())
        addTeardownBlock { latestNext.completion.cancel() }
        let nextQueue = await next.observation
        XCTAssertEqual(nextQueue.requestedGeneration, latestNext.generation)
        XCTAssertTrue([nextQueue.queuedGeneration, nextQueue.preparingGeneration, nextQueue.acceptedGeneration].contains(latestNext.generation))
        oldBackend.gateReads(read)
        let movingB = try await old.register(TrustedOwnerRecorder().owner(service: b.service))
        addTeardownBlock { movingB.completion.cancel(); read.release(); await replay.release() }
        try await wait { read.entered } // B's preparation passed the pending replacement on its source authority.
        let latestOld = try await old.register(TrustedOwnerRecorder().owner())
        addTeardownBlock { latestOld.completion.cancel() }
        let oldQueue = await old.observation
        XCTAssertEqual(oldQueue.requestedGeneration, latestOld.generation)
        XCTAssertTrue([oldQueue.queuedGeneration, oldQueue.preparingGeneration, oldQueue.acceptedGeneration].contains(latestOld.generation))
        XCTAssertEqual(oldQueue.acceptedGeneration, oldBinding.permit.generation)
        let heldNext = await next.observation; XCTAssertTrue([nextBinding.permit.generation, latestNext.generation].contains(heldNext.acceptedGeneration ?? 0))
        let backstop = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { [movingA, movingB, latestNext, latestOld].forEach { $0.completion.cancel() } }
        }
        defer { backstop.cancel() }
        read.release(); await replay.release()
        guard case .superseded = try await movingA.value() else { return XCTFail("Older A transfer activated") }
        guard case .superseded = try await movingB.value() else { return XCTFail("Older B transfer activated") }
        _ = try await accept(latestNext); _ = try await accept(latestOld)
        try await wait { await old.observation.departures == 0 }
        try await wait { await next.observation.departures == 0 }
    }
    func testDepartureAdmissionCannotActivateAfterInspectionInvalidation() throws {
        let departure = TrustedAuthorityDeparture(id: UUID(), serviceID: UUID(), registrationID: UUID())
        departure.prepared(.init(baseline: 1, registration: departure.registrationID, obligations: [])); departure.invalidatePreparation()
        var applied = false
        XCTAssertThrowsError(try departure.activate { applied = true }); XCTAssertFalse(applied)
        departure.prepared(.init(baseline: 1, registration: departure.registrationID, obligations: [])); try departure.activate { applied = true }; XCTAssertTrue(applied)
        departure.invalidatePreparation(); XCTAssertTrue(departure.activated)
        departure.close(); XCTAssertThrowsError(try departure.activate {})
    }
}
@MainActor private final class DepartureCompletion<Value: Sendable> {
    var value: Result<Value, Error>?
}
private final class DepartureStorageFault: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    var enabled: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
}
private actor DepartureSettlementGate {
    private(set) var entered = false
    private let completion = TrustedCompletionSignal()
    func wait() async { entered = true; try? await completion.wait(cancellable: false) }
    func release() { completion.finish() }
}
#endif
