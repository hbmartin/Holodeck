import Dependencies
import HolodeckCatalog

// Lives with the LAN client because the tvOS live catalog reads from the paired Mac.
extension DependencyValues {
    public var catalogService: CatalogService {
        get { self[CatalogServiceKey.self] }
        set { self[CatalogServiceKey.self] = newValue }
    }
}

nonisolated public enum CatalogServiceKey: DependencyKey {
    public static var liveValue: CatalogService {
        #if os(tvOS)
        @Dependency(\.localCatalogClient) var client
        return CatalogService(source: client.source, usesLocalNetwork: true)
        #else
        return CatalogService()
        #endif
    }
    public static let testValue = CatalogService.offline()
    public static let previewValue = CatalogService.offline()
}
