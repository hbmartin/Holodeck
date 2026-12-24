import Foundation

public struct SceneCoordinates: Sendable, Equatable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// NOAA solar calculator equations, geometric elevation without atmospheric refraction.
/// https://gml.noaa.gov/grad/solcalc/calcdetails.html
struct SolarPosition {
    let altitude: Double
    let azimuth: Double

    init(at date: Date, coordinates: SceneCoordinates) {
        let radians = Double.pi / 180
        let days = date.timeIntervalSince1970 / 86400
        let t = (days - 10957.5) / 36525 // Julian centuries from J2000.0
        let meanLongitude = (280.46646 + t * (36000.76983 + 0.0003032 * t)) * radians
        let anomaly = (357.52911 + t * (35999.05029 - 0.0001537 * t)) * radians
        let eccentricity = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let center = sin(anomaly) * (1.914602 - t * (0.004817 + 0.000014 * t))
            + sin(2 * anomaly) * (0.019993 - 0.000101 * t) + sin(3 * anomaly) * 0.000289
        let omega = (125.04 - 1934.136 * t) * radians
        let longitude = meanLongitude + (center - 0.00569 - 0.00478 * sin(omega)) * radians
        let tiltSeconds = 21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))
        let tilt = (23 + (26 + tiltSeconds / 60) / 60 + 0.00256 * cos(omega)) * radians
        let declination = asin(sin(tilt) * sin(longitude))

        let y = pow(tan(tilt / 2), 2)
        let equationOfTime = y * sin(2 * meanLongitude) - 2 * eccentricity * sin(anomaly)
            + 4 * eccentricity * y * sin(anomaly) * cos(2 * meanLongitude)
            - 0.5 * y * y * sin(4 * meanLongitude) - 1.25 * eccentricity * eccentricity * sin(2 * anomaly)
        let hourAngle = (days - floor(days) - 0.5) * 2 * .pi + coordinates.longitude * radians + equationOfTime
        let latitude = coordinates.latitude * radians
        let east = -cos(declination) * sin(hourAngle)
        let north = cos(latitude) * sin(declination) - sin(latitude) * cos(declination) * cos(hourAngle)
        let up = sin(latitude) * sin(declination) + cos(latitude) * cos(declination) * cos(hourAngle)
        altitude = atan2(up, hypot(east, north))
        let bearing = atan2(east, north)
        azimuth = bearing < 0 ? bearing + 2 * .pi : bearing
    }
}
