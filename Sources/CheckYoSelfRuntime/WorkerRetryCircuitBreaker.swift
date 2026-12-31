import Foundation

/// Sliding-window retry circuit breaker preventing infinite 2s worker respawn storms on persistent
/// camera or subprocess failures. Trips after `maxFailures` within `windowSec` with exponential backoff
/// (`2s → 4s → 8s → 16s → tripped`), requiring explicit user Retry (or `reset()`) once tripped.
public struct WorkerRetryCircuitBreaker: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case allow
        case backoff(until: TimeInterval)
        case tripped
    }

    public let maxFailures: Int
    public let windowSec: TimeInterval
    public let backoffStepsSec: [TimeInterval]

    private var failureTimestamps: [TimeInterval] = []
    private var nextAllowedAt: TimeInterval = 0
    public private(set) var isTripped: Bool = false

    public init(
        maxFailures: Int = 5,
        windowSec: TimeInterval = 60.0,
        backoffStepsSec: [TimeInterval] = [2.0, 4.0, 8.0, 16.0]
    ) {
        self.maxFailures = max(1, maxFailures)
        self.windowSec = max(1.0, windowSec)
        self.backoffStepsSec = backoffStepsSec.isEmpty ? [2.0] : backoffStepsSec
    }

    public var recentFailureCount: Int {
        failureTimestamps.count
    }

    public mutating func canStart(at now: TimeInterval) -> Decision {
        pruneOldFailures(at: now)
        if isTripped {
            return .tripped
        }
        if now < nextAllowedAt {
            return .backoff(until: nextAllowedAt)
        }
        return .allow
    }

    @discardableResult
    public mutating func recordFailure(at now: TimeInterval) -> Decision {
        pruneOldFailures(at: now)
        failureTimestamps.append(now)

        if failureTimestamps.count >= maxFailures {
            isTripped = true
            return .tripped
        }

        let stepIdx = min(failureTimestamps.count - 1, backoffStepsSec.count - 1)
        let delay = backoffStepsSec[stepIdx]
        nextAllowedAt = now + delay
        return .backoff(until: nextAllowedAt)
    }

    public mutating func recordSuccess() {
        failureTimestamps.removeAll(keepingCapacity: true)
        nextAllowedAt = 0
        isTripped = false
    }

    public mutating func reset() {
        failureTimestamps.removeAll(keepingCapacity: true)
        nextAllowedAt = 0
        isTripped = false
    }

    private mutating func pruneOldFailures(at now: TimeInterval) {
        let cutoff = now - windowSec
        failureTimestamps.removeAll(where: { $0 < cutoff })
    }
}
