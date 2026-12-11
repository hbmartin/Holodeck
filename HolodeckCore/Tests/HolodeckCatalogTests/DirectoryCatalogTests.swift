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

@MainActor
final class DirectoryCatalogTests: XCTestCase {
    func fixture() throws -> (URL, DirectoryCatalog) { try makeDirectoryCatalogFixture() }

    func testPreparedPublicationCannotLeakBeforeInstallationAndCanBeDiscarded() async throws {
        let (root, store) = try fixture()
        let initial = try await store.reload(from: root).catalog
        let shaderID = initial.shaders[0].id
        try Data("VERIFIED CANDIDATE\n".utf8).write(to: root.appendingPathComponent("shaders/\(shaderID)/body.metal"))
        let candidate = try await store.prepare(from: root)
        XCTAssertNotEqual(candidate.catalog.publicationRevision, initial.publicationRevision)
        let head = try JSONDecoder().decode(CatalogHead.self, from: await store.source.get(.head, 65_536))
        XCTAssertEqual(head.revision, initial.publicationRevision)
        let restored = try await store.cached()
        XCTAssertEqual(restored?.publicationRevision, initial.publicationRevision)
        do {
            _ = try await store.source.get(.asset(revision: candidate.catalog.publicationRevision, path: candidate.catalog.shaders[0].preview!.path), 8_388_608)
            XCTFail("Candidate assets escaped before push")
        } catch CatalogError.invalidResponse {}
        await store.discard(candidate.id)
        do { _ = try await store.install(candidate.id); XCTFail("Discarded candidate was installed") }
        catch CatalogError.invalidResponse {}
        let ready = try await store.prepare(from: root)
        let installed = try await store.install(ready.id).catalog
        XCTAssertEqual(installed.publicationRevision, candidate.catalog.publicationRevision)
        let published = try JSONDecoder().decode(CatalogHead.self, from: await store.source.get(.head, 65_536))
        XCTAssertEqual(published.revision, installed.publicationRevision)
    }

    func testUnpublishedHeadIsAnInvalidResponse() async throws {
        let (_, store) = try fixture()
        do {
            _ = try await store.source.get(.head, 65_536)
            XCTFail("An unpublished catalog returned a head")
        } catch CatalogError.invalidResponse {}
    }

    func testAssemblyRevisionAndGeneratedPreviewAreStableWithoutGit() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog
        XCTAssertEqual(first.shaders[0].source, "COMMON\nBODY\nFRAGMENT\n")
        XCTAssertEqual(first.publicationRevision.count, 64)
        let again = try await store.reload(from: root).catalog
        XCTAssertEqual(first.publicationRevision, again.publicationRevision)
        let image = try await store.source.get(.asset(revision: first.publicationRevision, path: first.shaders[0].preview!.path), 8_388_608)
        XCTAssertEqual(CatalogHash.sha256(image), first.shaders[0].preview!.hash)
        try first.snapshot.validate()
    }

    func testMaterialHelpersCollectionsDiscoveryAndAttributionArePreserved() async throws {
        let (root, store) = try fixture()
        let path = root.appendingPathComponent("shaders/plasma/metadata.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        metadata["shared"] = ["common", "material", "fragment"]
        metadata["discovery"] = ["tags": [" Warm ", "warm"], "moods": ["Calm"], "motion": "Slow"]
        try JSONSerialization.data(withJSONObject: metadata).write(to: path)
        try Data("MATERIAL\n".utf8).write(to: root.appendingPathComponent("shared/material.metal"))
        try Data("// Source: author attribution\nBODY\n".utf8).write(to: root.appendingPathComponent("shaders/plasma/body.metal"))
        let collection = CatalogCollection(id: "curated", name: "Curated", description: "Ordered scenes.", shaderIDs: ["plasma"])
        let encodedCollection = try JSONSerialization.jsonObject(with: JSONEncoder().encode(collection))
        try JSONSerialization.data(withJSONObject: ["shaders": ["plasma"], "defaultShaderID": "plasma", "collections": [encodedCollection]])
            .write(to: root.appendingPathComponent("index.json"))
        let loaded = try await store.reload(from: root).catalog
        XCTAssertEqual(loaded.shaders[0].source, "COMMON\nMATERIAL\n// Source: author attribution\nBODY\nFRAGMENT\n")
        XCTAssertEqual(loaded.snapshot.manifest.collections, [collection])
        XCTAssertEqual(loaded.shaders[0].discovery?.tags, ["warm"])
        XCTAssertEqual(loaded.shaders[0].discovery?.moods, ["calm"])
    }

    func testSuppliedAuthoringRepositoryLoadsAndCompilesNatively() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOLODECK_AUTHORING_FIXTURE"] else {
            throw XCTSkip("Set HOLODECK_AUTHORING_FIXTURE to test a local authoring directory.")
        }
        let root = URL(fileURLWithPath: path), destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: destination) }
        let store = DirectoryCatalog(directory: destination)
        let result = try await store.reload(from: root)
        XCTAssertTrue(result.previewWarnings.isEmpty, "All repository previews should render successfully")
        let loaded = result.catalog
        let index = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("index.json"))) as? [String: Any])
        XCTAssertEqual(loaded.shaders.map(\.id), index["shaders"] as? [String])
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let compiler = ShaderCompiler(device: device)
        for shader in loaded.shaders {
            _ = try await compiler.pipeline(for: shader)
            let preview = try XCTUnwrap(shader.preview)
            let generated = try await store.get(.asset(revision: loaded.publicationRevision, path: preview.path), limit: 8_388_608)
            XCTAssertTrue(PreviewPNG.isValid(generated))
            XCTAssertEqual(preview.hash, CatalogHash.sha256(generated))
        }
    }

    func testEditsStayUnpublishedUntilManualReloadAndSourcesAreImmutable() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog
        try Data("EDITED\n".utf8).write(to: root.appendingPathComponent("shaders/plasma/body.metal"))
        let before = try JSONDecoder().decode(CatalogHead.self, from: await store.source.get(.head, 65_536))
        XCTAssertEqual(before.revision, first.publicationRevision)
        let copied = try await store.source.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), 1_048_576)
        XCTAssertEqual(String(decoding: copied, as: UTF8.self), first.shaders[0].source)
        let second = try await store.reload(from: root).catalog
        XCTAssertNotEqual(second.publicationRevision, first.publicationRevision)
        XCTAssertEqual(second.shaders[0].source, "COMMON\nEDITED\nFRAGMENT\n")
    }

    func testInvalidReloadNamesFileAndRetainsCurrentSnapshot() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog
        let metadata = root.appendingPathComponent("shaders/plasma/metadata.json")
        try Data("not JSON".utf8).write(to: metadata)
        do { _ = try await store.reload(from: root); XCTFail("Invalid metadata accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("shaders/plasma/metadata.json")) }
        let head = try JSONDecoder().decode(CatalogHead.self, from: await store.source.get(.head, 65_536))
        XCTAssertEqual(head.revision, first.publicationRevision)
        let restarted = DirectoryCatalog(directory: root.deletingLastPathComponent().appendingPathComponent("head"))
        let recovered = try await restarted.cached()
        XCTAssertEqual(recovered?.publicationRevision, first.publicationRevision)
    }

    func testAllowlistAndSourceBoundsRejectArbitraryFiles() async throws {
        let (root, store) = try fixture()
        let catalog = try await store.reload(from: root).catalog
        for path in ["../index.json", "shaders/plasma/body.metal", "index.json", "/etc/passwd", "https://example.com/catalog.json", "https://example.com/preview.png"] {
            do { _ = try await store.source.get(.asset(revision: catalog.publicationRevision, path: path), 100); XCTFail(path) }
            catch CatalogError.invalidResponse {}
        }
        do { _ = try await store.source.get(.asset(revision: catalog.publicationRevision, path: "sources/plasma.metal"), 2); XCTFail("Bound ignored") }
        catch CatalogError.oversizedResponse {}
        try FileManager.default.removeItem(at: root.appendingPathComponent("shaders/plasma/body.metal"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("shaders/plasma/body.metal"), withDestinationURL: URL(fileURLWithPath: "/etc/passwd"))
        do { _ = try await store.reload(from: root); XCTFail("Escaping symlink accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("body.metal")) }
    }

    func testConnectionPinsRetainOldAssetsAcrossSeveralReloads() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog, connection = UUID()
        _ = try await store.get(.head, limit: 65_536, pinFor: connection)
        for text in ["SECOND", "THIRD", "FOURTH"] {
            try Data(text.utf8).write(to: root.appendingPathComponent("shaders/plasma/body.metal"))
            _ = try await store.reload(from: root)
        }
        let old = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576)
        XCTAssertEqual(String(decoding: old, as: UTF8.self), first.shaders[0].source)
        await store.release(connection)
        do { _ = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576); XCTFail("Unleased old revision retained") }
        catch CatalogError.invalidResponse {}
    }
}

@MainActor
extension DirectoryCatalogTests {
    private func assertNoStages(_ directory: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertFalse(contents.contains { $0.lastPathComponent.hasPrefix("stage-") }, file: file, line: line)
    }

    func testRestartAndUnchangedReloadRepairMissingAndCorruptPublicationAssets() async throws {
        for path in ["sources/plasma.metal", "previews/plasma.png", "catalog.json"] {
            for missing in [false, true] {
                let (root, store) = try fixture()
                let first = try await store.reload(from: root).catalog
                let directory = root.deletingLastPathComponent().appendingPathComponent("head")
                let asset = directory.appendingPathComponent(first.publicationRevision).appendingPathComponent(path)
                let expected = try Data(contentsOf: asset)
                if missing { try FileManager.default.removeItem(at: asset) }
                else { try Data("CORRUPT".utf8).write(to: asset) }
                let restarted = DirectoryCatalog(directory: directory)
                do { _ = try await restarted.cached(); XCTFail("Damaged publication restored: \(path)") } catch {}
                let repaired = try await restarted.reload(from: root).catalog
                XCTAssertEqual(repaired.publicationRevision, first.publicationRevision)
                let served = try await restarted.get(.asset(revision: repaired.publicationRevision, path: path), limit: 8_388_608)
                XCTAssertEqual(served, expected)
                let restored = try await restarted.cached()
                XCTAssertEqual(restored?.publicationRevision, first.publicationRevision)
                try assertNoStages(directory)
            }
        }
    }

    func testOversizedPublicationAssetsAreRepairedWithinExistingBounds() async throws {
        for (path, limit) in [("sources/plasma.metal", 1_048_576), ("previews/plasma.png", 8_388_608), ("catalog.json", 2_097_152)] {
            let (root, store) = try fixture()
            let first = try await store.reload(from: root).catalog
            let directory = root.deletingLastPathComponent().appendingPathComponent("head")
            let asset = directory.appendingPathComponent(first.publicationRevision).appendingPathComponent(path)
            let expected = try Data(contentsOf: asset)
            try Data(repeating: 0, count: limit + 1).write(to: asset)
            _ = try await store.reload(from: root)
            let served = try await store.get(.asset(revision: first.publicationRevision, path: path), limit: limit)
            XCTAssertEqual(served, expected)
            try assertNoStages(directory)
        }
    }

    func testIntactPublicationIsReusedWithoutSwappingItsFiles() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog
        let directory = root.deletingLastPathComponent().appendingPathComponent("head")
        let asset = directory.appendingPathComponent(first.publicationRevision).appendingPathComponent("sources/plasma.metal")
        let inode = try FileManager.default.attributesOfItem(atPath: asset.path)[.systemFileNumber] as? NSNumber
        var files = DirectoryCatalogFileOperations()
        files.swap = { _, _ in throw POSIXError(.EIO) }
        let restarted = DirectoryCatalog(directory: directory, files: files)
        let reused = try await restarted.reload(from: root).catalog
        XCTAssertEqual(reused.publicationRevision, first.publicationRevision)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: asset.path)[.systemFileNumber] as? NSNumber, inode)
        try assertNoStages(directory)
    }

    func testExistingManifestMustMatchCandidateEvenWhenAssetHashesAreValid() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog
        let directory = root.deletingLastPathComponent().appendingPathComponent("head")
        let manifestURL = directory.appendingPathComponent(first.publicationRevision).appendingPathComponent("catalog.json")
        let expected = try Data(contentsOf: manifestURL)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: expected) as? [String: Any])
        var entries = try XCTUnwrap(wire["shaders"] as? [[String: Any]])
        entries[0]["name"] = "Unexpected title"; wire["shaders"] = entries
        try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys]).write(to: manifestURL)
        let restarted = DirectoryCatalog(directory: directory)
        do { _ = try await restarted.cached(); XCTFail("Altered metadata restored under its original revision") }
        catch CatalogError.invalidManifest {}
        let repaired = try await restarted.reload(from: root).catalog
        XCTAssertEqual(repaired.publicationRevision, first.publicationRevision)
        let served = try await restarted.get(.asset(revision: repaired.publicationRevision, path: "catalog.json"), limit: 2_097_152)
        XCTAssertEqual(served, expected)
        try assertNoStages(directory)
    }

    func testSwapAndMarkerFailuresPreserveCurrentPublicationAndCleanupStages() async throws {
        for failure in ["swap", "marker"] {
            let (root, store) = try fixture()
            let first = try await store.reload(from: root).catalog
            let other = root.deletingLastPathComponent().appendingPathComponent("other-authoring")
            try FileManager.default.copyItem(at: root, to: other)
            try Data("SECOND\n".utf8).write(to: other.appendingPathComponent("shaders/plasma/body.metal"))
            let current = try await store.reload(from: other).catalog
            let directory = root.deletingLastPathComponent().appendingPathComponent("head")
            let marker = directory.appendingPathComponent("current.json")
            let markerBefore = try Data(contentsOf: marker)
            let damaged = directory.appendingPathComponent(first.publicationRevision).appendingPathComponent("sources/plasma.metal")
            try Data("CORRUPT".utf8).write(to: damaged)
            var files = DirectoryCatalogFileOperations()
            if failure == "swap" { files.swap = { _, _ in throw POSIXError(.ENOTSUP) } }
            else { files.writeMarker = { _, _ in throw POSIXError(.EIO) } }
            let restarted = DirectoryCatalog(directory: directory, files: files)
            _ = try await restarted.cached()
            do { _ = try await restarted.reload(from: root); XCTFail("Injected \(failure) failure ignored") }
            catch let error as POSIXError { XCTAssertEqual(error.code, failure == "swap" ? .ENOTSUP : .EIO) }
            let head = try JSONDecoder().decode(CatalogHead.self, from: await restarted.get(.head, limit: 65_536))
            XCTAssertEqual(head.revision, current.publicationRevision)
            XCTAssertEqual(try Data(contentsOf: marker), markerBefore)
            let active = try await restarted.get(.asset(revision: current.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576)
            XCTAssertEqual(String(decoding: active, as: UTF8.self), current.shaders[0].source)
            XCTAssertEqual(String(decoding: try Data(contentsOf: damaged), as: UTF8.self), failure == "swap" ? "CORRUPT" : first.shaders[0].source)
            do { _ = try await restarted.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576); XCTFail("Failed publication became allowlisted") }
            catch CatalogError.invalidResponse {}
            try assertNoStages(directory)
        }
    }

    func testRepairedPublicationRemainsLeasedAcrossFurtherReloads() async throws {
        let (root, store) = try fixture()
        let first = try await store.reload(from: root).catalog
        let directory = root.deletingLastPathComponent().appendingPathComponent("head")
        let connection = UUID()
        _ = try await store.get(.head, limit: 65_536, pinFor: connection)
        try Data("CORRUPT".utf8).write(to: directory.appendingPathComponent(first.publicationRevision).appendingPathComponent("sources/plasma.metal"))
        _ = try await store.reload(from: root)
        for text in ["SECOND", "THIRD", "FOURTH"] {
            try Data(text.utf8).write(to: root.appendingPathComponent("shaders/plasma/body.metal"))
            _ = try await store.reload(from: root)
        }
        let repaired = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576)
        XCTAssertEqual(String(decoding: repaired, as: UTF8.self), first.shaders[0].source)
        await store.release(connection)
        do { _ = try await store.get(.asset(revision: first.publicationRevision, path: "sources/plasma.metal"), limit: 1_048_576); XCTFail("Released repair retained") }
        catch CatalogError.invalidResponse {}
        try assertNoStages(directory)
    }
}
#endif
