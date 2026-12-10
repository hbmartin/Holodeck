import Foundation
import HolodeckCatalog

/// Recorded repository content belongs to test bundles only, never Holodeck.app.
nonisolated package enum TestCatalog {
    package static let data: Data = {
        let url = TestFixtures.url("CatalogFixture.json")!
        return try! Data(contentsOf: url)
    }()
    package static let snapshot: CatalogSnapshot = {
        let value = try! JSONDecoder().decode(CatalogSnapshot.self, from: data)
        return value
    }()
    package static let catalog = try! snapshot.validated()
    package static var shaders: [ShaderDefinition] { catalog.shaders }
    package static var initialShader: ShaderDefinition { catalog.initialShader }
    package static let storage = CatalogStorage(read: { name in
        if name == "snapshot.json" { return data }
        return try? preview(named: name)
    }, write: { _, _ in }, remove: { _ in })
    package static func preview(named name: String) throws -> Data {
        guard let url = TestFixtures.url(name) else { throw CatalogError.invalidPreview }
        return try Data(contentsOf: url)
    }
}
