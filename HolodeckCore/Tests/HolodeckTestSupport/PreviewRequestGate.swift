import Foundation

/// Holds preview image requests until a test completes them.
package actor PreviewRequestGate {
    package init() {}
    package private(set) var requestCount = 0
    private var requests: [String: CheckedContinuation<Data, Never>] = [:]
    private var observers: [String: CheckedContinuation<Void, Never>] = [:]
    package func image(_ path: String) async -> Data {
        requestCount += 1
        return await withCheckedContinuation { continuation in
            requests[path] = continuation
            observers.removeValue(forKey: path)?.resume()
        }
    }
    package func waitForRequest(_ path: String) async {
        if requests[path] != nil { return }
        await withCheckedContinuation { observers[path] = $0 }
    }
    package func complete(_ path: String, data: Data) {
        requests.removeValue(forKey: path)?.resume(returning: data)
    }
}
