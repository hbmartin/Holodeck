#if os(macOS)
import Foundation
import XCTest
import Network
import Metal
import Clocks
import MetalShaderRuntime
@testable import HolodeckCatalog
@testable import HolodeckRequestModel
@testable import HolodeckLAN
@testable import HolodeckHost
import HolodeckTestSupport

/// Pairing, TLS, approval and lease tests for the Mac catalog server.
@MainActor
final class LocalCatalogServerTests: XCTestCase {
    private func fixture() throws -> (URL, DirectoryCatalog) { try makeDirectoryCatalogFixture() }

    func testTestSecretCleanupRejectsBothProductionNamespaces() async throws {
        let (_, catalog) = try fixture()
        let servers = [LocalCatalogServer(catalog: catalog), LocalCatalogServer.testFlight(catalog: catalog)]
        for server in servers {
            do {
                try await server.clearTestSecrets()
                XCTFail("A production server accepted test secret cleanup")
            } catch is LocalCatalogServer.TestSecretCleanupDenied {
                let state = await server.currentState
                XCTAssertEqual(state.message, LocalServerState().message)
            }
        }
    }

    private func tlsClient(_ server: LocalCatalogServer, pin: String? = nil) async throws -> (LocalConnection, LocalTrust) {
        var port: UInt16?
        for _ in 0..<250 {
            port = await server.listeningPort
            if let port, port > 0 { break }
            port = nil
            try await Task.sleep(for: .milliseconds(20))
        }
        let trust = LocalTrust()
        let channel = LocalConnection(NWConnection(host: "127.0.0.1", port: .init(rawValue: try XCTUnwrap(port))!,
            using: NWParameters(tls: trust.options(expected: pin), tcp: .init())))
        try await channel.start()
        addTeardownBlock { channel.cancel() }
        return (channel, trust)
    }

    func testTrustedReplacementRetiresOldTransportAndPreservesActualReapprovalAndQueuedWork() async throws {
        let (root, catalog) = try fixture(); let snapshot = try await catalog.reload(from: root).catalog
        let service = ShaderRequestService(catalog: catalog, directory: root.appendingPathComponent("requests"), workerScript: root.appendingPathComponent("unused.py"))
        await service.suspend(); try await service.initialize(configuration: .init(repository: root.path, enabled: true))
        let gate = RecoveryGate(), device = UUID().uuidString
        let seed = RequestRevocationIntent(operationID: UUID(), deviceID: device)
        let backend = TrustedBackendFixture(try TrustedTVApprovals(approvals: [ApprovedTV(id: device, name: "Preloaded", tokenHash: CatalogHash.sha256(Data("seed-token".utf8)))], revocations: [seed]).encoded())
        let authority = backend.coordinator(), namespace = "handoff-tls-" + UUID().uuidString
        let first = LocalCatalogServer(catalog: catalog, testingNamespace: namespace, beforeRevocationReplay: { if $0.operationID != seed.operationID { try await gate.wait() } }, trustedApprovals: authority)
        let replacement = LocalCatalogServer(catalog: catalog, testingNamespace: namespace, trustedApprovals: authority)
        addTeardownBlock { await first.stop(); try await replacement.clearTestSecrets() }
        // Preload the future replacement with an intent and token that will both become obsolete.
        try await replacement.revoke("never-approved")
        await first.setRequestService(service); try await first.start()
        func pair() async throws -> (LocalConnection, String, String) {
            let (client, trust) = try await tlsClient(first)
            var message = LocalMessage(operation: "pair"); message.deviceID = device; message.name = "Replacement TV"
            let pending = try await client.exchange(LocalPacket(message: message)); XCTAssertEqual(pending.message.operation, "pending")
            let state = await first.currentState
            try await first.approve(XCTUnwrap(state.pending.first).id)
            let response = try await client.exchange(LocalPacket(message: .init(operation: "pairStatus")))
            return (client, try XCTUnwrap(response.message.token), try XCTUnwrap(trust.fingerprint))
        }
        let (_, oldToken, pin) = try await pair()
        let oldAuthorization = try await first.requestAuthorization(for: device)
        let revoke = Task { try await first.revoke(device) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await gate.hasEntered) { guard ContinuousClock.now < deadline else { throw LocalCatalogError.timeout }; try await Task.sleep(for: .milliseconds(5)) }
        let (newSession, newToken, _) = try await pair(); XCTAssertNotEqual(newToken, oldToken)
        let reapprovedAuthorization = try await first.requestAuthorization(for: device)
        await gate.release(); try await revoke.value
        let png = try RequestScreenshot.encode(pixels: Data([128, 64, 32, 255]), width: 1, height: 1, bytesPerRow: 4)
        let request = ShaderRequest(prompt: "Preserve accepted work during replacement", context: .init(shader: snapshot.initialShader, screenshot: png, animationTime: 1, width: 1920, height: 1080))
        let response = try await newSession.exchange(LocalPacket(message: .init(operation: "requestSubmit"), payload: JSONEncoder().encode(ShaderRequestControl(request: request))))
        XCTAssertNil(response.message.error)
        let before = await service.allJobs(); XCTAssertEqual(before.first?.stage, .queued)
        await replacement.setRequestService(service); try await replacement.start()
        XCTAssertFalse(oldAuthorization.isCurrent); XCTAssertFalse(reapprovedAuthorization.isCurrent)
        let oldPort = await first.listeningPort; XCTAssertNil(oldPort)
        let retired = await first.currentState; XCTAssertTrue(retired.message.contains("replaced"))
        let (oldClient, _) = try await tlsClient(replacement, pin: pin)
        var authentication = LocalMessage(operation: "authenticate"); authentication.deviceID = device; authentication.token = oldToken
        let rejected = try await oldClient.exchange(LocalPacket(message: authentication)); XCTAssertEqual(rejected.message.error, "revoked")
        let (currentClient, _) = try await tlsClient(replacement, pin: pin)
        authentication.token = newToken
        let accepted = try await currentClient.exchange(LocalPacket(message: authentication)); XCTAssertNil(accepted.message.error)
        let status = try await currentClient.exchange(LocalPacket(message: .init(operation: "requestStatus"), payload: JSONEncoder().encode(ShaderRequestControl(requestID: request.id))))
        XCTAssertNil(status.message.error)
        let after = await service.allJobs(); XCTAssertEqual(after.first?.id, request.id); XCTAssertEqual(after.first?.stage, .queued)
        let stored = try TrustedTVApprovals.decode(XCTUnwrap(backend.read()))
        XCTAssertTrue(stored.revocations.isEmpty); XCTAssertEqual(stored.approvals.first?.tokenHash, CatalogHash.sha256(Data(newToken.utf8)))
    }

    func testTLSApprovalCredentialReconnectRevocationAndHostPin() async throws {
        let (root, store) = try fixture()
        let catalog = try await store.reload(from: root).catalog
        let namespace = "test-" + UUID().uuidString
        let server = LocalCatalogServer(catalog: store, testingNamespace: namespace)
        addTeardownBlock { try await server.clearTestSecrets() }
        try await server.start()
        let (client, trust) = try await tlsClient(server)
        let hello = try await client.exchange(LocalPacket(message: .init(operation: "hello")))
        XCTAssertNotNil(hello.message.serverID)
        var asset = LocalMessage(operation: "asset"); asset.request = .head; asset.limit = 65_536
        let forbidden = try await client.exchange(LocalPacket(message: asset))
        XCTAssertEqual(forbidden.message.error, "revoked")
        XCTAssertTrue(forbidden.payload.isEmpty)
        let device = UUID().uuidString
        var pair = LocalMessage(operation: "pair"); pair.deviceID = device; pair.name = "Test Apple TV"
        let stream = await server.updates()
        let response = try await client.exchange(LocalPacket(message: pair))
        XCTAssertEqual(response.message.operation, "pending")
        var iterator = stream.makeAsyncIterator()
        var request: TVApproval?
        while let update = await iterator.next() { if let first = update.pending.first { request = first; break } }
        let approval = try XCTUnwrap(request)
        let code = try await client.pairingCode()
        XCTAssertEqual(approval.code, code)
        try await server.approve(approval.id)
        let approved = try await client.exchange(LocalPacket(message: .init(operation: "pairStatus")))
        let token = try XCTUnwrap(approved.message.token)
        let head = try await client.exchange(LocalPacket(message: asset))
        XCTAssertEqual(try JSONDecoder().decode(CatalogHead.self, from: head.payload).revision, catalog.publicationRevision)
        let pin = try XCTUnwrap(trust.fingerprint)
        client.cancel()
        // Restart the service to exercise persistent identity and approvals.
        await server.stop()
        let restarted = LocalCatalogServer(catalog: store, testingNamespace: namespace)
        addTeardownBlock { try await restarted.clearTestSecrets() }
        try await restarted.start()
        let (reconnected, sameTrust) = try await tlsClient(restarted, pin: pin)
        XCTAssertEqual(sameTrust.fingerprint, pin)
        var auth = LocalMessage(operation: "authenticate"); auth.deviceID = device; auth.token = token
        let authenticated = try await reconnected.exchange(LocalPacket(message: auth))
        XCTAssertNil(authenticated.message.error)
        let available = try await reconnected.exchange(LocalPacket(message: asset))
        XCTAssertFalse(available.payload.isEmpty)
        try await restarted.revoke(device)
        let (revoked, _) = try await tlsClient(restarted, pin: pin)
        let denial = try await revoked.exchange(LocalPacket(message: auth))
        XCTAssertEqual(denial.message.error, "revoked")
        do { _ = try await tlsClient(restarted, pin: String(repeating: "0", count: 64)); XCTFail("Changed public key accepted") }
        catch {}
    }

    func testReapprovalDuringRevocationReplayPreservesNewTokenAndRejectsOldAuthorization() async throws {
        let (root, catalog) = try fixture(); _ = try await catalog.reload(from: root)
        let requests = ShaderRequestService(catalog: catalog, directory: root.deletingLastPathComponent().appendingPathComponent("request-reapproval"))
        await requests.suspend(); try await requests.initialize(configuration: .init(repository: root.path))
        let gate = RecoveryGate(), server = LocalCatalogServer(catalog: catalog, testingNamespace: "reapproval-" + UUID().uuidString,
            beforeRevocationReplay: { _ in try await gate.wait() })
        await server.setRequestService(requests)
        addTeardownBlock { await gate.release(); try await server.clearTestSecrets() }
        try await server.start()
        let device = UUID().uuidString
        func pair() async throws -> (LocalConnection, String) {
            let client = try await tlsClient(server).0
            var message = LocalMessage(operation: "pair"); message.deviceID = device; message.name = "Reapproved TV"
            _ = try await client.exchange(LocalPacket(message: message))
            let pending = await server.currentState.pending.first
            try await server.approve(XCTUnwrap(pending).id)
            let response = try await client.exchange(LocalPacket(message: .init(operation: "pairStatus")))
            return (client, try XCTUnwrap(response.message.token))
        }
        let (_, oldToken) = try await pair(), oldAuthorization = try await server.requestAuthorization(for: device)
        let revoked = Task { try await server.revoke(device) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await gate.hasEntered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.hasEntered; XCTAssertTrue(entered)
        let (_, newToken) = try await pair(); XCTAssertNotEqual(oldToken, newToken)
        let currentAuthorization = try await server.requestAuthorization(for: device)
        XCTAssertFalse(oldAuthorization.isCurrent); XCTAssertTrue(currentAuthorization.isCurrent)
        await gate.release(); try await revoked.value
        var message = LocalMessage(operation: "authenticate"); message.deviceID = device
        let oldClient = try await tlsClient(server).0; message.token = oldToken
        let old = try await oldClient.exchange(LocalPacket(message: message)); XCTAssertEqual(old.message.error, "revoked")
        let newClient = try await tlsClient(server).0; message.token = newToken
        let fresh = try await newClient.exchange(LocalPacket(message: message)); XCTAssertNil(fresh.message.error)
        XCTAssertTrue(currentAuthorization.isCurrent)
    }

    func testShaderRequestControlRequiresAuthenticatedTVAndKeepsAssetFraming() async throws {
        let (root, store) = try fixture()
        let catalog = try await store.reload(from: root).catalog
        let requests = ShaderRequestService(catalog: store, directory: root.deletingLastPathComponent().appendingPathComponent("requests"))
        await requests.suspend()
        try await requests.start(configuration: .init(model: "fixture", enabled: true))
        let server = LocalCatalogServer(catalog: store, testingNamespace: "test-" + UUID().uuidString)
        await server.setRequestService(requests)
        addTeardownBlock { try await server.clearTestSecrets() }
        try await server.start()
        let (channel, _) = try await tlsClient(server)
        let hello = try await channel.exchange(LocalPacket(message: .init(operation: "hello")))
        XCTAssertEqual(hello.message.capabilities, ["shaderRequests1", "requestPhotos1"])
        let denied = try await channel.exchange(LocalPacket(message: .init(operation: "requestStatus"), payload: JSONEncoder().encode(ShaderRequestControl())))
        XCTAssertEqual(denied.message.error, "revoked")
        let device = UUID().uuidString
        var pair = LocalMessage(operation: "pair"); pair.deviceID = device; pair.name = "Request TV"
        _ = try await channel.exchange(LocalPacket(message: pair))
        var iterator = await server.updates().makeAsyncIterator()
        while let state = await iterator.next() {
            if let approval = state.pending.first { try await server.approve(approval.id); break }
        }
        _ = try await channel.exchange(LocalPacket(message: .init(operation: "pairStatus")))
        let png = try RequestScreenshot.encode(pixels: Data([0, 0, 0, 255]), width: 1, height: 1, bytesPerRow: 4)
        let request = ShaderRequest(prompt: "Make it blue", context: .init(shader: catalog.shaders[0], screenshot: png, animationTime: 3, width: 1920, height: 1080))
        let submitted = try await channel.exchange(LocalPacket(message: .init(operation: "requestSubmit"), payload: JSONEncoder().encode(ShaderRequestControl(request: request))))
        let accepted = try JSONDecoder().decode(ShaderRequestControlReply.self, from: submitted.payload)
        XCTAssertEqual(accepted.jobs.first?.id, request.id)
        XCTAssertEqual(accepted.jobs.first?.deviceID, device)
        var asset = LocalMessage(operation: "asset"); asset.request = .head; asset.limit = 65_536
        let head = try await channel.exchange(LocalPacket(message: asset))
        XCTAssertEqual(try JSONDecoder().decode(CatalogHead.self, from: head.payload).revision, catalog.publicationRevision)
        try await server.revoke(device)
        let jobs = await requests.allJobs()
        XCTAssertEqual(jobs.first?.stage, .cancelled)
    }

    func testDeclinedTVReceivesNoCredentialOrAssets() async throws {
        let (root, store) = try fixture()
        _ = try await store.reload(from: root)
        let server = LocalCatalogServer(catalog: store, testingNamespace: "test-" + UUID().uuidString)
        addTeardownBlock { try await server.clearTestSecrets() }
        try await server.start()
        let (client, _) = try await tlsClient(server)
        let stream = await server.updates()
        var pair = LocalMessage(operation: "pair"); pair.deviceID = UUID().uuidString; pair.name = "Declined TV"
        _ = try await client.exchange(LocalPacket(message: pair))
        var iterator = stream.makeAsyncIterator()
        while let update = await iterator.next() {
            if let request = update.pending.first { await server.decline(request.id); break }
        }
        let denial = try await client.exchange(LocalPacket(message: .init(operation: "pairStatus")))
        XCTAssertEqual(denial.message.error, "rejected"); XCTAssertNil(denial.message.token)
    }

    func testBonjourDiscoveryPairingAndRememberedClientReconnect() async throws {
        guard ProcessInfo.processInfo.environment["HOLODECK_LAN_TEST"] == "1" else {
            throw XCTSkip("Set HOLODECK_LAN_TEST=1 on a Mac with local-network access.")
        }
        let (root, store) = try fixture()
        let catalog = try await store.reload(from: root).catalog
        let namespace = "test-lan-" + UUID().uuidString
        let server = LocalCatalogServer(catalog: store, testingNamespace: namespace, advertise: true)
        let client = LocalCatalogClient(testingNamespace: namespace)
        addTeardownBlock { try await server.clearTestSecrets(); try await client.clearTestSecrets() }
        try await server.start()
        let serverID = await server.serverID
        let id = try XCTUnwrap(serverID)
        await client.start(deviceName: "LAN test TV")
        let deadline = ContinuousClock().now.advanced(by: .seconds(35))
        var didChoose = false, didApprove = false
        while ContinuousClock().now < deadline {
            let state = await client.currentState
            if !didChoose, state.macs.contains(where: { $0.id == id }) {
                didChoose = true
                await client.choose(id)
            }
            if case .awaitingApproval(let code) = state.status,
               let request = await server.currentState.pending.first {
                XCTAssertEqual(code, request.code)
                try await server.approve(request.id); didApprove = true
            }
            if case .connected = state.status { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let state = await client.currentState
        guard case .connected = state.status else { return XCTFail("LAN connection failed: \(state.status.message); discovered \(state.macs.count) Macs; server: \(await server.currentState.message)") }
        XCTAssertTrue(didChoose); XCTAssertTrue(didApprove)
        let head = try JSONDecoder().decode(CatalogHead.self, from: await client.source.get(.head, 65_536))
        XCTAssertEqual(head.revision, catalog.publicationRevision)
        await client.stop()
        let remembered = LocalCatalogClient(testingNamespace: namespace)
        addTeardownBlock { try await remembered.clearTestSecrets() }
        await remembered.start(deviceName: "LAN test TV")
        let reconnectDeadline = ContinuousClock().now.advanced(by: .seconds(35))
        while ContinuousClock().now < reconnectDeadline {
            if case .connected = await remembered.currentState.status { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let reconnected = await remembered.currentState
        guard case .connected = reconnected.status else { return XCTFail("Remembered client failed: \(reconnected.status.message)") }
        let pending = await server.currentState.pending
        XCTAssertTrue(pending.isEmpty)
        let cachedHead = try JSONDecoder().decode(CatalogHead.self, from: await remembered.source.get(.head, 65_536))
        XCTAssertEqual(cachedHead.revision, head.revision)
    }

    private func waitForSessionCount(_ count: Int, server: LocalCatalogServer) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await server.sessionCount != count {
            guard ContinuousClock.now < deadline else { XCTFail("Session cleanup timed out"); throw LocalCatalogError.timeout }
            await Task.yield()
        }
    }
    func testAbsoluteApprovalDeadlineReclaimsAllSlotsDespiteRepeatedHello() async throws {
        let (root, store) = try fixture(); _ = try await store.reload(from: root)
        let clock = TestClock()
        let server = LocalCatalogServer(catalog: store, testingNamespace: "test-" + UUID().uuidString, clock: clock)
        addTeardownBlock { try await server.clearTestSecrets() }
        try await server.start()
        var clients: [LocalConnection] = []
        for _ in 0..<16 { clients.append(try await tlsClient(server).0) }
        try await waitForSessionCount(16, server: server)
        do { _ = try await tlsClient(server); XCTFail("Seventeenth session accepted") } catch {}
        for _ in 0..<10 {
            _ = try await clients[0].exchange(LocalPacket(message: .init(operation: "hello")))
            await clock.advance(by: .seconds(29))
        }
        let count = await server.sessionCount
        XCTAssertEqual(count, 16)
        await clock.advance(by: .seconds(10))
        try await waitForSessionCount(0, server: server)
        let replacement = try await tlsClient(server).0
        let response = try await replacement.exchange(LocalPacket(message: .init(operation: "hello")))
        XCTAssertNotNil(response.message.serverID)
    }
    func testApprovedIdleSessionOutlivesDeadlineAndEveryClosureReleasesItsPublication() async throws {
        for mode in ["close", "revoke", "stop"] {
            let (root, store) = try fixture(); let first = try await store.reload(from: root).catalog
            let clock = TestClock()
            let server = LocalCatalogServer(catalog: store, testingNamespace: "test-" + UUID().uuidString, clock: clock)
            addTeardownBlock { try await server.clearTestSecrets() }
            try await server.start()
            let client = try await tlsClient(server).0
            let deviceID = UUID().uuidString
            var pair = LocalMessage(operation: "pair"); pair.deviceID = deviceID; pair.name = "Idle TV"
            _ = try await client.exchange(LocalPacket(message: pair))
            let pending = await server.currentState.pending.first
            try await server.approve(XCTUnwrap(pending).id)
            _ = try await client.exchange(LocalPacket(message: .init(operation: "pairStatus")))
            var asset = LocalMessage(operation: "asset"); asset.request = .head; asset.limit = 65_536
            _ = try await client.exchange(LocalPacket(message: asset))
            await clock.advance(by: .seconds(600))
            let count = await server.sessionCount
            XCTAssertEqual(count, 1, "Approved healthy idle connection expired")
            for body in ["SECOND", "THIRD", "FOURTH"] {
                try Data(body.utf8).write(to: root.appendingPathComponent("shaders/plasma/body.metal"))
                _ = try await store.reload(from: root)
            }
            _ = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576)
            switch mode {
            case "revoke": try await server.revoke(deviceID)
            case "stop": await server.stop()
            default: client.cancel()
            }
            try await waitForSessionCount(0, server: server)
            do {
                _ = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576)
                XCTFail("Closed connection retained its publication")
            } catch CatalogError.invalidResponse {}
        }
    }
    func testApprovalDeadlineRemovesPendingRequestWithoutPolling() async throws {
        let (root, store) = try fixture(); _ = try await store.reload(from: root)
        let clock = TestClock()
        let server = LocalCatalogServer(catalog: store, testingNamespace: "test-" + UUID().uuidString, clock: clock)
        addTeardownBlock { try await server.clearTestSecrets() }
        try await server.start()
        let client = try await tlsClient(server).0
        var pair = LocalMessage(operation: "pair"); pair.deviceID = UUID().uuidString; pair.name = "Absent TV"
        _ = try await client.exchange(LocalPacket(message: pair))
        let request = await server.currentState.pending.first
        let id = try XCTUnwrap(request).id
        await clock.advance(by: .seconds(300))
        try await waitForSessionCount(0, server: server)
        try await server.approve(id)
        let state = await server.currentState
        XCTAssertTrue(state.pending.isEmpty); XCTAssertTrue(state.approved.isEmpty)
    }

    func testClosureWaitsForLateCatalogReadBeforeReleasingItsLease() async throws {
        for mode in ["close", "revoke", "stop"] {
            let (root, store) = try fixture(); let first = try await store.reload(from: root).catalog
            let gate = RecoveryGate()
            let server = LocalCatalogServer(catalog: store, testingNamespace: "test-" + UUID().uuidString,
                readAsset: { request, limit, id in
                    try await gate.wait()
                    return try await store.get(request, limit: limit, pinFor: id)
                })
            addTeardownBlock { await gate.release(); try await server.clearTestSecrets() }
            try await server.start()
            let client = try await tlsClient(server).0
            let deviceID = UUID().uuidString
            var pair = LocalMessage(operation: "pair"); pair.deviceID = deviceID; pair.name = "Reading TV"
            _ = try await client.exchange(LocalPacket(message: pair))
            let pending = await server.currentState.pending.first
            try await server.approve(XCTUnwrap(pending).id)
            _ = try await client.exchange(LocalPacket(message: .init(operation: "pairStatus")))
            let request = Task {
                var asset = LocalMessage(operation: "asset"); asset.request = .head; asset.limit = 65_536
                return try await client.exchange(LocalPacket(message: asset))
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await gate.hasEntered) {
                guard ContinuousClock.now < deadline else { XCTFail("Catalog read did not start"); throw LocalCatalogError.timeout }
                await Task.yield()
            }
            switch mode {
            case "revoke": try await server.revoke(deviceID)
            case "stop": await server.stop()
            default: client.cancel()
            }
            let count = await server.sessionCount
            XCTAssertEqual(count, 1, "Read was finalized before draining")
            await gate.release()
            _ = await request.result
            try await waitForSessionCount(0, server: server)
            for body in ["SECOND", "THIRD", "FOURTH"] {
                try Data(body.utf8).write(to: root.appendingPathComponent("shaders/plasma/body.metal"))
                _ = try await store.reload(from: root)
            }
            do {
                _ = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576)
                XCTFail("Late catalog read recreated an orphaned lease")
            } catch CatalogError.invalidResponse {}
        }
    }
}
#endif
