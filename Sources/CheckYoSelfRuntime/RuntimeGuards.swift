import CoreGraphics
import Foundation
import CheckYoSelfCore

// MARK: - TooClose v0.3.0 Conflict Guard (IMP-008)

public struct TooCloseConflictStatus: Equatable, Sendable {
    public let isRunning: Bool
    public let isInstalled: Bool

    public init(isRunning: Bool, isInstalled: Bool) {
        self.isRunning = isRunning
        self.isInstalled = isInstalled
    }

    public var shouldPauseMonitoring: Bool { isRunning }

    public var guidanceMessage: String {
        if isRunning {
            return """
            TooClose (com.tooclose.app) is currently running alongside Check Yo Self. Running both posture monitors at once can cause dual camera contention.

            Recommended steps:
            1. Quit TooClose from your menu bar.
            2. Move /Applications/TooClose.app to Trash when you're ready to switch.
            3. Sit upright and click "Calibrate Upright Posture (2s)" in Check Yo Self.

            Your legacy com.tooclose.app preferences are never modified or deleted by Check Yo Self.
            """
        }
        return """
        Legacy /Applications/TooClose.app was detected on this Mac. Check Yo Self uses its own settings (com.checkyoself.app) and leaves TooClose untouched. Move /Applications/TooClose.app to Trash if you no longer need it.
        """
    }
}

public struct TooCloseConflictGuard: Sendable {
    public static let legacyBundleIdentifier = "com.tooclose.app"
    public static let legacyAppPath = "/Applications/TooClose.app"

    private let isRunningCheck: @Sendable () -> Bool
    private let isInstalledCheck: @Sendable () -> Bool

    public init(
        isRunning: @escaping @Sendable () -> Bool,
        isInstalled: @escaping @Sendable () -> Bool
    ) {
        self.isRunningCheck = isRunning
        self.isInstalledCheck = isInstalled
    }

    public func evaluate() -> TooCloseConflictStatus {
        TooCloseConflictStatus(
            isRunning: isRunningCheck(),
            isInstalled: isInstalledCheck()
        )
    }
}

// MARK: - Legacy AirPods Defaults Containment (IMP-009)

public struct LegacyAirPodsContainmentResult: Equatable, Sendable {
    public let isContained: Bool
    public let shouldPauseMonitoring: Bool
    public let shouldStartCamera: Bool
    public let shouldStartAirPods: Bool
    public let noticeMessage: String?

    public init(
        isContained: Bool,
        shouldPauseMonitoring: Bool,
        shouldStartCamera: Bool,
        shouldStartAirPods: Bool,
        noticeMessage: String?
    ) {
        self.isContained = isContained
        self.shouldPauseMonitoring = shouldPauseMonitoring
        self.shouldStartCamera = shouldStartCamera
        self.shouldStartAirPods = shouldStartAirPods
        self.noticeMessage = noticeMessage
    }
}

public enum LegacyAirPodsContainment {
    public static let notice = "AirPods Only is not included in Check Yo Self v0.4.0. Monitoring is paused so the camera will not activate unexpectedly — choose a camera schedule under Check Every whenever you're ready."

    /// Ensures pre-seeded `checkyoself.checkSchedule = "airPodsOnly"` lands safely paused
    /// with ZERO silent camera fallback and ZERO CoreMotion/AirPods startup.
    public static func evaluate(schedule: CheckSchedule) -> LegacyAirPodsContainmentResult {
        if schedule == .airPodsOnly {
            return LegacyAirPodsContainmentResult(
                isContained: true,
                shouldPauseMonitoring: true,
                shouldStartCamera: false,
                shouldStartAirPods: false,
                noticeMessage: notice
            )
        }
        return LegacyAirPodsContainmentResult(
            isContained: false,
            shouldPauseMonitoring: false,
            shouldStartCamera: schedule.usesCamera,
            shouldStartAirPods: false,
            noticeMessage: nil
        )
    }
}

// MARK: - Permission Trace Rate Limiter (IMP-007)

public struct PermissionTraceRateLimiter: Equatable, Sendable {
    public let minIntervalSec: TimeInterval
    private var lastEmittedAt: TimeInterval?

    public init(minIntervalSec: TimeInterval = 60.0) {
        self.minIntervalSec = max(1.0, minIntervalSec)
    }

    public mutating func shouldEmit(at now: TimeInterval) -> Bool {
        if let last = lastEmittedAt, (now - last) < minIntervalSec {
            return false
        }
        lastEmittedAt = now
        return true
    }

    public mutating func reset() {
        lastEmittedAt = nil
    }
}

// MARK: - System Power Gate State Machine (IMP-006)

/// Pure state backing `SystemPowerGate`. Crucially:
/// - `didWake()` (which fires on macOS Dark Wake) does NOT clear `isDisplayAsleep`!
/// - Only `screensDidWake()` clears `isDisplayAsleep`.
/// - Supports initial screen-lock state from `CGSessionCopyCurrentDictionary()` with safe `false` fallback.
public struct SystemPowerGateState: Equatable, Sendable {
    public private(set) var isDisplayAsleep: Bool
    public private(set) var isScreenLocked: Bool
    public private(set) var isSessionResigned: Bool
    public private(set) var isLowPowerMode: Bool
    public private(set) var thermalState: ProcessInfo.ThermalState

    public init(
        isDisplayAsleep: Bool = false,
        isScreenLocked: Bool = false,
        isSessionResigned: Bool = false,
        isLowPowerMode: Bool = false,
        thermalState: ProcessInfo.ThermalState = .nominal
    ) {
        self.isDisplayAsleep = isDisplayAsleep
        self.isScreenLocked = isScreenLocked
        self.isSessionResigned = isSessionResigned
        self.isLowPowerMode = isLowPowerMode
        self.thermalState = thermalState
    }

    public var isScreenUnavailable: Bool {
        isDisplayAsleep || isScreenLocked || isSessionResigned
    }

    public var isLowPowerOrWarm: Bool {
        isLowPowerMode || thermalState == .serious
    }

    public var continuousIntervalSec: TimeInterval {
        isLowPowerOrWarm ? 3.0 : 2.0
    }

    public var isThermalCritical: Bool {
        thermalState == .critical
    }

    public mutating func screensDidSleep() { isDisplayAsleep = true }
    public mutating func systemWillSleep() { isDisplayAsleep = true }

    /// Dark Wake fires `didWakeNotification` without waking the display; keep `isDisplayAsleep` latched!
    public mutating func systemDidWake() { /* intentionally does not clear isDisplayAsleep */ }

    public mutating func screensDidWake() { isDisplayAsleep = false }
    public mutating func screenDidLock() { isScreenLocked = true }
    public mutating func screenDidUnlock() { isScreenLocked = false }
    public mutating func sessionDidResign() { isSessionResigned = true }
    public mutating func sessionDidBecomeActive() { isSessionResigned = false }
    public mutating func updateLowPowerMode(_ enabled: Bool) { isLowPowerMode = enabled }
    public mutating func updateThermalState(_ state: ProcessInfo.ThermalState) { thermalState = state }

    /// Safely extracts the undocumented `CGSSessionScreenIsLocked` boolean from a `CGSessionCopyCurrentDictionary`
    /// snapshot, defaulting cleanly to `false` if absent or non-boolean.
    public static func parseSessionLocked(from sessionDict: [String: Any]?) -> Bool {
        guard let dict = sessionDict else { return false }
        if let flag = dict["CGSSessionScreenIsLocked"] as? Bool {
            return flag
        }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return num.boolValue
        }
        return false
    }
}

// MARK: - Call Yield & Multi-Device Conflict Coordinator (IMP-005)

/// Coordinates camera-in-use conflict detection and clear debouncing (`>= 2.0s`) across idle, pulsed,
/// and active `--stream` states without falsely blaming our own built-in camera worker.
public struct CallYieldCoordinator: Equatable, Sendable {
    public let clearDebounceSec: TimeInterval
    private var conflictActive: Bool = false
    private var clearCandidateSince: TimeInterval?

    public init(clearDebounceSec: TimeInterval = 2.0) {
        self.clearDebounceSec = max(0.5, clearDebounceSec)
    }

    public var isYielding: Bool { conflictActive }

    /// Called when a worker explicitly reports `camera_in_use` (from `wasInterruptedNotification` or
    /// `isInUseByAnotherApplication` KVO) or when a non-self CMIO camera becomes active.
    public mutating func recordExternalConflict(at now: TimeInterval) {
        conflictActive = true
        clearCandidateSince = nil
    }

    /// Evaluates whether camera monitoring should remain yielded for an external call.
    /// - Parameters:
    ///   - workerActiveOrGrace: True when our own worker owns the built-in camera or is within post-stop CMIO grace.
    ///   - anyCameraRunning: True when any CMIO device reports `DeviceIsRunningSomewhere`.
    ///   - otherCameraRunningExcludingBuiltIn: True when a secondary/external/virtual CMIO device is running.
    ///   - now: Monotonic timestamp in seconds.
    /// - Returns: `true` if monitoring must stay paused for `.cameraInUse`.
    public mutating func evaluate(
        workerActiveOrGrace: Bool,
        anyCameraRunning: Bool,
        otherCameraRunningExcludingBuiltIn: Bool,
        at now: TimeInterval
    ) -> Bool {
        let externalDetected: Bool
        if workerActiveOrGrace {
            // While our own worker owns the built-in camera, still detect secondary/external/virtual cameras!
            externalDetected = otherCameraRunningExcludingBuiltIn
        } else {
            externalDetected = anyCameraRunning
        }

        if externalDetected {
            conflictActive = true
            clearCandidateSince = nil
            return true
        }

        guard conflictActive else {
            return false
        }

        // Require `clearDebounceSec` of sustained clear status before re-arming camera after a video call.
        if let since = clearCandidateSince {
            if (now - since) >= clearDebounceSec {
                conflictActive = false
                clearCandidateSince = nil
                return false
            }
            return true
        } else {
            clearCandidateSince = now
            return true
        }
    }

    public mutating func reset() {
        conflictActive = false
        clearCandidateSince = nil
    }
}

// MARK: - Lid Sensor Retry & Clamshell Policy (IMP-006)

/// Prevents permanent `isSetupAttempted` latching when `IOHIDManagerOpen` fails transiently,
/// retrying cleanly after `retryCooldownSec`, while combining SPU angle readings with `AppleClamshellState`.
public struct LidSensorRetryPolicy: Equatable, Sendable {
    public let retryCooldownSec: TimeInterval
    public let closedAngleThresholdDeg: Double
    private var lastFailedAttemptAt: TimeInterval?

    public init(retryCooldownSec: TimeInterval = 30.0, closedAngleThresholdDeg: Double = 32.0) {
        self.retryCooldownSec = max(1.0, retryCooldownSec)
        self.closedAngleThresholdDeg = closedAngleThresholdDeg
    }

    public func shouldAttemptSetup(at now: TimeInterval) -> Bool {
        guard let lastFail = lastFailedAttemptAt else { return true }
        return (now - lastFail) >= retryCooldownSec
    }

    public mutating func recordSetupFailure(at now: TimeInterval) {
        lastFailedAttemptAt = now
    }

    public mutating func recordSetupSuccess() {
        lastFailedAttemptAt = nil
    }

    /// Combines cross-MacBook `AppleClamshellState` (M1–M4) with optional SPU hinge angle (`< 32°`).
    public func isLidClosed(clamshellClosed: Bool?, angleDegrees: Double?) -> Bool {
        if clamshellClosed == true {
            return true
        }
        if let angle = angleDegrees, angle.isFinite, angle < closedAngleThresholdDeg {
            return true
        }
        return false
    }
}

// MARK: - Meter Bar Truthfulness & HUD Clamping Helpers (IMP-007 & REL-018)

public enum MeterBarMath {
    /// Computes the pure `Duck / Drop` bar progress from `verticalDrop` (and bottom-edge clip) ONLY,
    /// completely independent of chin-down `pitchProgress` so pitch-only tilts never inflate the Duck/Drop bar.
    public static func duckDropProgress(
        verticalDrop: Double,
        threshold: Double,
        clippedBottomEdge: Bool,
        faceLostAfterDuck: Bool
    ) -> Double {
        if faceLostAfterDuck {
            return 1.35
        }
        let dropProg = max(0.0, verticalDrop) / max(0.01, threshold)
        return clippedBottomEdge ? max(1.2, dropProg) : dropProg
    }

    /// Clamps a HUD panel rectangle strictly inside `visibleFrame` with optional inset padding.
    public static func clampPanelFrame(_ frame: CGRect, within visibleFrame: CGRect, margin: CGFloat = 8.0) -> CGRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }
        let usable = visibleFrame.insetBy(dx: min(margin, visibleFrame.width * 0.1), dy: min(margin, visibleFrame.height * 0.1))
        var clamped = frame
        if clamped.size.width > usable.width {
            clamped.size.width = usable.width
        }
        if clamped.size.height > usable.height {
            clamped.size.height = usable.height
        }
        let minX = usable.minX
        let maxX = max(minX, usable.maxX - clamped.size.width)
        let minY = usable.minY
        let maxY = max(minY, usable.maxY - clamped.size.height)
        clamped.origin.x = min(maxX, max(minX, clamped.origin.x))
        clamped.origin.y = min(maxY, max(minY, clamped.origin.y))
        return clamped
    }
}
