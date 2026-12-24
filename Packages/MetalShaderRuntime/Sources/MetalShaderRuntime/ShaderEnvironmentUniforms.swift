import Metal

/// Local wall time, season and solar direction for fragment buffer 2.
nonisolated public struct ShaderEnvironmentUniforms: Sendable, Equatable {
    public var daySeconds: Float
    public var yearFraction: Float
    public var sunAltitude: Float
    public var sunAzimuth: Float

    public init(daySeconds: Float, yearFraction: Float, sunAltitude: Float, sunAzimuth: Float) {
        self.daySeconds = daySeconds
        self.yearFraction = yearFraction
        self.sunAltitude = sunAltitude
        self.sunAzimuth = sunAzimuth
    }

    /// Source-hash cached renders must be independent of time and location.
    public static let preview = Self(daySeconds: 57600, yearFraction: 0.25, sunAltitude: 0.39, sunAzimuth: 4.36)

    public func bind(to encoder: any MTLRenderCommandEncoder) {
        var uniforms = self
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Self>.stride, index: 2)
    }
}
