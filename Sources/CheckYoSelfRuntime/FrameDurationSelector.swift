import CoreMedia
import Foundation

/// Pure value representation of `AVFrameRateRange` (which is `AV_INIT_UNAVAILABLE`) so frame-duration
/// clamping is exhaustively unit-testable without camera hardware.
public struct FrameRateRangeSpec: Equatable, Sendable {
    public let minFrameRate: Double
    public let maxFrameRate: Double
    public let minFrameDuration: CMTime
    public let maxFrameDuration: CMTime

    public init(
        minFrameRate: Double,
        maxFrameRate: Double,
        minFrameDuration: CMTime,
        maxFrameDuration: CMTime
    ) {
        self.minFrameRate = minFrameRate
        self.maxFrameRate = maxFrameRate
        self.minFrameDuration = minFrameDuration
        self.maxFrameDuration = maxFrameDuration
    }

    public var isValid: Bool {
        minFrameRate.isFinite
            && maxFrameRate.isFinite
            && minFrameRate > 0
            && maxFrameRate >= minFrameRate
            && minFrameDuration.isNumeric
            && maxFrameDuration.isNumeric
            && CMTimeCompare(minFrameDuration, .zero) > 0
            && CMTimeCompare(minFrameDuration, maxFrameDuration) <= 0
    }
}

/// Selects and strictly clamps a hardware-supported camera frame duration to prevent uncatchable
/// Objective-C `NSInvalidArgumentException` (`SIGABRT`) on fractional-FPS cameras (29.97, 14.985, 7.5 fps).
public enum FrameDurationSelector {
    public static func select(from ranges: [FrameRateRangeSpec], targetFPS: Double = 10.0) -> CMTime? {
        let validRanges = ranges.filter(\.isValid)
        guard let bestRange = validRanges.min(by: { $0.minFrameRate < $1.minFrameRate }) else {
            return nil
        }

        // Fixed frame-rate range (e.g., 29.97 fps = 1001/30000): return exact hardware duration directly.
        if CMTimeCompare(bestRange.minFrameDuration, bestRange.maxFrameDuration) == 0 {
            return bestRange.minFrameDuration
        }

        let safeTargetFPS = targetFPS.isFinite && targetFPS > 0 ? targetFPS : 10.0
        let desiredFPS = min(bestRange.maxFrameRate, max(bestRange.minFrameRate, safeTargetFPS))
        let candidate = CMTimeMakeWithSeconds(1.0 / desiredFPS, preferredTimescale: 600)

        let clamped = CMTimeClampToRange(
            candidate,
            range: CMTimeRange(start: bestRange.minFrameDuration, end: bestRange.maxFrameDuration)
        )

        // Final exact guard against timescale rounding drift outside [minFrameDuration, maxFrameDuration].
        if CMTimeCompare(clamped, bestRange.minFrameDuration) < 0 {
            return bestRange.minFrameDuration
        }
        if CMTimeCompare(clamped, bestRange.maxFrameDuration) > 0 {
            return bestRange.maxFrameDuration
        }
        return clamped
    }
}
