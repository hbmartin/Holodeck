import Foundation

/// Recorded fixtures shared by the HolodeckCore test targets.
package enum TestFixtures {
    /// A file in the TestSupport folder, such as `CatalogFixture.json`.
    package static func url(_ name: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "TestSupport")
    }
}
