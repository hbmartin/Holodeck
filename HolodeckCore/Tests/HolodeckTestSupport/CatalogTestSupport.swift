import Foundation
import Clocks
import XCTest
import HolodeckCatalog

@MainActor
package enum CatalogTestFixtures {
    package static func candidate(ninth: Bool = false) -> CatalogSnapshot {
        var snapshot = TestCatalog.snapshot
        snapshot.publicationRevision = String(repeating: "a", count: 40)
        if ninth {
            var entry = snapshot.manifest.shaders[0]
            entry.id = "ninth-shader"
            entry.name = "Ninth Shader"
            entry.sourcePath = "sources/ninth-shader.metal"
            entry.previewPath = "previews/ninth-shader.png"
            snapshot.manifest.shaders.append(entry)
            snapshot.sources[entry.id] = snapshot.sources["plasma"]
        }
        return snapshot
    }

    package static func makeService(_ candidate: CatalogSnapshot, box: CatalogTestBox = CatalogTestBox(), cached: Bool = true) throws -> CatalogService {
        var responses: [String: Data] = [
            "/head": Data("{\"revision\":\"\(candidate.publicationRevision)\"}".utf8),
            "/catalog.json": try JSONEncoder().encode(candidate.manifest)
        ]
        for entry in candidate.manifest.shaders {
            responses["/\(entry.sourcePath)"] = candidate.sources[entry.id].map { Data($0.utf8) }
        }
        box.setResponses(responses)
        let storage = CatalogStorage(read: { name in
            if let value = try box.storage.read(name) { return value }
            return cached && name == "snapshot.json" ? TestCatalog.data : nil
        }, write: box.storage.write, remove: box.storage.remove)
        return CatalogService(source: box.source, storage: storage, clock: box.clock)
    }
}

nonisolated final package class CatalogTestBox: @unchecked Sendable {
    package init() {}
    private let lock = NSLock()
    private var stored: [String: Data] = [:]
    private var responses: [String: Data] = [:]
    private var requests: [CatalogRequest] = []
    private var reads: [String] = []
    private var writes: [String] = []
    private var removals: [String] = []
    private var readOnMain = false
    package let clock = TestClock()
    private var failing = false
    package var files: [String: Data] { lock.withLock { stored } }
    package var responseFiles: [String: Data] { lock.withLock { responses } }
    package var urls: [CatalogRequest] { lock.withLock { requests } }
    package var storageReads: [String] { lock.withLock { reads } }
    package var storageRemovals: [String] { lock.withLock { removals } }
    package var storageWrites: [String] { lock.withLock { writes } }
    package var storageReadOnMain: Bool { lock.withLock { readOnMain } }
    package var failWrites: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    package func setResponses(_ values: [String: Data]) { lock.withLock { responses = values } }
    package var source: CatalogSource {
        CatalogSource(kind: .standard) { [self] url, _ in
            try lock.withLock {
                requests.append(url)
                let path: String
                switch url { case .head: path = "/head"; case .asset(_, let value): path = "/" + value }
                guard let response = responses[path] else { throw CatalogError.invalidResponse }
                return response
            }
        }
    }
    package var storage: CatalogStorage {
        CatalogStorage(read: { [self] name in lock.withLock {
            reads.append(name)
            readOnMain = readOnMain || Thread.isMainThread
            return stored[name]
        } }, write: { [self] name, data in
            try lock.withLock {
                if failing { throw CatalogError.invalidResponse }
                stored[name] = data
                writes.append(name)
            }
        }, remove: { [self] name in lock.withLock {
            stored[name] = nil; removals.append(name)
        } })
    }
}

package actor RefreshGate {
    package let started: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    private var open = false
    package init(started: XCTestExpectation) { self.started = started }
    package func hold() async {
        started.fulfill()
        guard !open else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    package func release() {
        open = true
        continuation?.resume()
        continuation = nil
    }
}
