#if os(macOS)
import Foundation
import XCTest
import HolodeckCatalog

extension XCTestCase {
    /// An authoring folder with one shader that uses shared helpers, and a DirectoryCatalog that publishes it
    /// into a temporary head. Both are removed when the test finishes.
    package func makeDirectoryCatalogFixture() throws -> (URL, DirectoryCatalog) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("authoring")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try Data("COMMON\n".utf8).write(to: root.appendingPathComponent("shared/common.metal"))
        try Data("FRAGMENT\n".utf8).write(to: root.appendingPathComponent("shared/fragment.metal"))
        let entry = TestCatalog.snapshot.manifest.shaders[0]
        let directory = root.appendingPathComponent("shaders/\(entry.id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        metadata["shared"] = ["common", "fragment"]
        try JSONSerialization.data(withJSONObject: metadata).write(to: directory.appendingPathComponent("metadata.json"))
        try Data("BODY\n".utf8).write(to: directory.appendingPathComponent("body.metal"))
        try JSONSerialization.data(withJSONObject: ["shaders": [entry.id], "defaultShaderID": entry.id]).write(to: root.appendingPathComponent("index.json"))
        let cache = base.appendingPathComponent("head/preview-cache")
        let previews = ShaderPreviewGenerator(directory: cache) { _ in
            try PreviewPNG.gradient(colors: entry.colors)
        }
        return (root, DirectoryCatalog(directory: base.appendingPathComponent("head"), previewGenerator: previews))
    }
}
#endif
