import Foundation

/// Display-cadence arithmetic shared by renderers and frame-rate monitors.
nonisolated public enum FramePacing {
    /// The highest rate at or below `preferred` that divides the display rate evenly
    /// (within a small tolerance), so frames land on display refreshes.
    public static func attainableTarget(displayFramesPerSecond rate: Double, preferred: Double = 30) -> Double {
        guard rate.isFinite, rate > 0, preferred.isFinite, preferred > 0 else { return 30 }
        let nearest = max(1, (rate / preferred).rounded())
        let tolerance = max(0.01, nearest * preferred * 0.001)
        let divisor = abs(rate - nearest * preferred) <= tolerance + rate.ulp ? nearest : max(1, ceil(rate / preferred))
        return min(preferred, rate / divisor)
    }
}
