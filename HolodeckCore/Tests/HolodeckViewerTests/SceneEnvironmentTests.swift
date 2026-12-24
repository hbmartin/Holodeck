import Dependencies
import Foundation
import XCTest
@testable import HolodeckViewer

final class SceneEnvironmentTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let calendar = Calendar(identifier: .gregorian)

    private func date(_ timestamp: String) -> Date {
        ISO8601DateFormatter().date(from: timestamp)!
    }

    func testSolarDirectionAtNoonAndNight() {
        let noon = date("2026-06-21T12:00:00Z")
        let greenwich = SceneCoordinates(latitude: 51.48, longitude: 0)
        let sun = SolarPosition(at: noon, coordinates: greenwich)
        XCTAssertEqual(sun.altitude * 180 / .pi, 62, accuracy: 1)
        XCTAssertEqual(sun.azimuth, .pi, accuracy: 0.03)
        XCTAssertLessThan(SolarPosition(at: noon.addingTimeInterval(43200), coordinates: greenwich).altitude, 0)
        let sydney = SolarPosition(at: date("2026-06-21T02:00:00Z"),
                                   coordinates: SceneCoordinates(latitude: -33.87, longitude: 151.21))
        XCTAssertGreaterThan(cos(sydney.azimuth), 0.999)
        let equator = SolarPosition(at: date("2026-03-20T12:00:00Z"),
                                    coordinates: SceneCoordinates(latitude: 0, longitude: 0))
        XCTAssertEqual(equator.altitude, .pi / 2, accuracy: 0.04)
    }

    @MainActor func testLocalMidnightTimeZoneChangesAndMinuteRefresh() {
        let cache = EnvironmentCache()
        let start = date("2026-03-20T23:59:50Z")
        let first = cache.uniforms(at: start, calendar: calendar, timeZone: utc)
        XCTAssertEqual(first.daySeconds, 86390)
        let next = cache.uniforms(at: start.addingTimeInterval(10.25), calendar: calendar, timeZone: utc)
        XCTAssertEqual(next.daySeconds, 0.25)
        XCTAssertEqual(first.sunAzimuth, next.sunAzimuth)
        let minute = cache.uniforms(at: start.addingTimeInterval(60), calendar: calendar, timeZone: utc)
        XCTAssertNotEqual(first.sunAzimuth, minute.sunAzimuth)
        let east = cache.uniforms(at: start.addingTimeInterval(61), calendar: calendar, timeZone: TimeZone(secondsFromGMT: 3600)!)
        XCTAssertEqual(east.daySeconds, 3651)
        XCTAssertNotEqual(east.sunAzimuth, minute.sunAzimuth)
    }

    @MainActor func testOffsetChangeDuringTheCachedMinute() {
        let cache = EnvironmentCache()
        let zone = TimeZone(identifier: "America/New_York")!
        let before = date("2026-03-08T06:59:59Z")
        XCTAssertEqual(cache.uniforms(at: before, calendar: calendar, timeZone: zone).daySeconds, 7199)
        let after = before.addingTimeInterval(1)
        XCTAssertEqual(cache.uniforms(at: after, calendar: calendar, timeZone: zone).daySeconds, 10800)
        XCTAssertEqual(cache.uniforms(at: before, calendar: calendar, timeZone: zone).daySeconds, 7199)
    }

    func testLegacyAliasesUseTheGeographicCity() {
        XCTAssertEqual(TimeZoneCities.coordinates["Pacific/Yap"], SceneCoordinates(latitude: 9.516667, longitude: 138.133333))
        for (alias, city) in [("Pacific/Ponape", "Pacific/Pohnpei"), ("Pacific/Truk", "Pacific/Chuuk"),
                              ("Africa/Asmera", "Africa/Asmara"), ("Iceland", "Atlantic/Reykjavik"),
                              ("America/Virgin", "America/St_Thomas")] {
            XCTAssertNotNil(TimeZoneCities.coordinates[city])
            XCTAssertEqual(TimeZoneCities.coordinates[alias], TimeZoneCities.coordinates[city], alias)
        }
    }

    @MainActor func testCityFallbackAndSouthernSeasons() {
        let noon = date("2026-06-21T12:00:00Z")
        let zone = TimeZone(identifier: "Australia/Sydney")!
        let pacific = EnvironmentCache.fallback(for: TimeZone(identifier: "US/Pacific")!, at: noon)
        XCTAssertEqual(pacific.latitude, 34.05, accuracy: 0.02)
        XCTAssertEqual(pacific, EnvironmentCache.fallback(for: TimeZone(identifier: "America/Los_Angeles")!, at: noon))
        let city = EnvironmentCache.fallback(for: zone, at: noon)
        XCTAssertEqual(city.latitude, -33.87, accuracy: 0.01)
        XCTAssertEqual(city.longitude, 151.22, accuracy: 0.01)
        XCTAssertEqual(EnvironmentCache.fallback(for: TimeZone(secondsFromGMT: -18000)!, at: noon),
                       SceneCoordinates(latitude: 40, longitude: -75))
        let environment = withDependencies {
            $0.date.now = noon
            $0.timeZone = zone
            $0.calendar = calendar
        } operation: { SceneEnvironment.live() }
        let south = environment.uniforms()
        XCTAssertEqual(south.daySeconds, 22 * 3600)
        XCTAssertEqual(south.sunAltitude, Float(SolarPosition(at: noon, coordinates: city).altitude))
        environment.setCoordinates(SceneCoordinates(latitude: 40, longitude: 0))
        let north = environment.uniforms()
        XCTAssertEqual(abs(north.yearFraction - south.yearFraction), 0.5, accuracy: 0.0001)
        XCTAssertEqual(north.yearFraction, 0.5, accuracy: 0.01)
        environment.setCoordinates(SceneCoordinates(latitude: 0, longitude: 0))
        XCTAssertEqual(environment.uniforms().yearFraction, north.yearFraction)
        environment.setCoordinates(SceneCoordinates(latitude: -0.0, longitude: 0))
        XCTAssertEqual(environment.uniforms().yearFraction, south.yearFraction)
        environment.setCoordinates(nil)
        XCTAssertEqual(environment.uniforms(), south)
    }
}
