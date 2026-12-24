import CoreLocation
import Dependencies
import HolodeckCore

@MainActor
protocol SunLocation: AnyObject {
    func sceneNeedsSun()
}

final class NoSunLocation: SunLocation {
    func sceneNeedsSun() {
        // Test hosts and fixtures must never prompt for location.
    }
}

extension DependencyValues {
    nonisolated var sunLocation: @MainActor @Sendable () -> any SunLocation {
        get { self[SunLocationKey.self] }
        set { self[SunLocationKey.self] = newValue }
    }
}

nonisolated private enum SunLocationKey: DependencyKey {
    static let liveValue: @MainActor @Sendable () -> any SunLocation = { TVSunLocation.shared }
    static let testValue: @MainActor @Sendable () -> any SunLocation = { NoSunLocation() }
}

@MainActor
protocol SunLocationManager: AnyObject {
    var authorizationStatus: CLAuthorizationStatus { get }
    var delegate: (any CLLocationManagerDelegate)? { get set }
    var desiredAccuracy: CLLocationAccuracy { get set }
    func requestWhenInUseAuthorization()
    func requestLocation()
}

extension CLLocationManager: SunLocationManager {}

@MainActor
final class TVSunLocation: NSObject, SunLocation, @preconcurrency CLLocationManagerDelegate {
    static let shared: TVSunLocation = {
        @Dependency(\.sceneEnvironment) var environment
        return TVSunLocation(manager: CLLocationManager(), defaults: .standard, environment: environment)
    }()

    private static let key = "holodeck.sunCoordinates"
    private let manager: any SunLocationManager
    private let defaults: UserDefaults
    private let environment: SceneEnvironment
    private var needsSun = false
    private var requestedLocation = false

    init(manager: any SunLocationManager, defaults: UserDefaults, environment: SceneEnvironment) {
        self.manager = manager
        self.defaults = defaults
        self.environment = environment
        super.init()
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.delegate = self
        if authorized, let saved = defaults.array(forKey: Self.key) as? [Double], saved.count == 2 {
            environment.setCoordinates(SceneCoordinates(latitude: saved[0], longitude: saved[1]))
        }
        authorizationChanged()
    }

    private var authorized: Bool {
        manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
    }

    func sceneNeedsSun() {
        if !needsSun, manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        needsSun = true
        authorizationChanged()
    }

    func locationManagerDidChangeAuthorization(_: CLLocationManager) {
        authorizationChanged()
    }

    func authorizationChanged() {
        guard authorized else {
            requestedLocation = false
            defaults.removeObject(forKey: Self.key)
            environment.setCoordinates(nil)
            return
        }
        if needsSun, !requestedLocation {
            requestedLocation = true
            manager.requestLocation()
        }
    }

    func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last else {
            requestedLocation = false
            return
        }
        accept(fix)
    }

    func accept(_ fix: CLLocation) {
        guard authorized, fix.horizontalAccuracy >= 0,
              CLLocationCoordinate2DIsValid(fix.coordinate) else {
            requestedLocation = false
            return
        }
        let latitude = (fix.coordinate.latitude * 10).rounded() / 10
        let longitude = (fix.coordinate.longitude * 10).rounded() / 10
        defaults.set([latitude, longitude], forKey: Self.key)
        environment.setCoordinates(SceneCoordinates(latitude: latitude, longitude: longitude))
    }

    func locationManager(_: CLLocationManager, didFailWithError _: Error) {
        // Keep the fallback and retry on the next activation, without a callback loop.
        requestedLocation = false
        if !authorized { authorizationChanged() }
    }
}
