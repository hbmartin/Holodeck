import Dependencies
import Foundation
import MetalShaderRuntime

public struct SceneEnvironment: Sendable {
    public var uniforms: @MainActor @Sendable () -> ShaderEnvironmentUniforms
    public var setCoordinates: @MainActor @Sendable (SceneCoordinates?) -> Void

    public init(uniforms: @escaping @MainActor @Sendable () -> ShaderEnvironmentUniforms,
                setCoordinates: @escaping @MainActor @Sendable (SceneCoordinates?) -> Void) {
        self.uniforms = uniforms
        self.setCoordinates = setCoordinates
    }

    static func live() -> Self {
        @Dependency(\.date) var date
        @Dependency(\.calendar) var calendar
        @Dependency(\.timeZone) var timeZone
        let cache = EnvironmentCache()
        return Self(uniforms: { [date, calendar, timeZone] in
            cache.uniforms(at: date.now, calendar: calendar, timeZone: timeZone)
        }, setCoordinates: { cache.coordinates = $0 })
    }
}

@MainActor
final class EnvironmentCache {
    var coordinates: SceneCoordinates? {
        didSet { anchor = nil }
    }
    private struct Anchor {
        let date: Date
        let zoneID: String
        let offset: Int
        let seconds: Double
        let season: Float
        let sun: SolarPosition
    }
    private var anchor: Anchor?

    nonisolated init() {}

    static func fallback(for zone: TimeZone, at date: Date) -> SceneCoordinates {
        TimeZoneCities.coordinates[zone.identifier]
            ?? SceneCoordinates(latitude: 40, longitude: Double(zone.secondsFromGMT(for: date)) / 240)
    }

    func uniforms(at date: Date, calendar: Calendar, timeZone: TimeZone) -> ShaderEnvironmentUniforms {
        let offset = timeZone.secondsFromGMT(for: date)
        if let anchor, anchor.zoneID == timeZone.identifier, anchor.offset == offset,
           (0..<60).contains(date.timeIntervalSince(anchor.date)) {
            return uniforms(from: anchor, at: date)
        }

        let location = coordinates ?? Self.fallback(for: timeZone, at: date)
        // Use the solar year even when the system calendar is lunar.
        var local = calendar.identifier == .gregorian ? calendar : Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        let year = local.dateInterval(of: .year, for: date)!
        // December 21 is the northern midwinter anchor, eleven days before January 1.
        let phase = (date.timeIntervalSince(year.start) + 11 * 86400) / year.duration
        // A rounded fix just south of the equator has latitude -0.0.
        let season = (phase + (location.latitude.sign == .minus ? 0.5 : 0)).truncatingRemainder(dividingBy: 1)
        let wallTime = date.timeIntervalSince1970 + Double(offset)
        let current = Anchor(date: date, zoneID: timeZone.identifier, offset: offset,
                             seconds: wallTime - floor(wallTime / 86400) * 86400, season: Float(season),
                             sun: SolarPosition(at: date, coordinates: location))
        anchor = current
        return uniforms(from: current, at: date)
    }

    private func uniforms(from anchor: Anchor, at date: Date) -> ShaderEnvironmentUniforms {
        let seconds = (anchor.seconds + date.timeIntervalSince(anchor.date)).truncatingRemainder(dividingBy: 86400)
        return ShaderEnvironmentUniforms(daySeconds: min(Float(seconds), Float(86400).nextDown),
                                         yearFraction: anchor.season, sunAltitude: Float(anchor.sun.altitude),
                                         sunAzimuth: Float(anchor.sun.azimuth))
    }
}
