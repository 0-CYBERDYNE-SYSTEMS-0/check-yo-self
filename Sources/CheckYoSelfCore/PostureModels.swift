import Foundation

public enum CheckSchedule: String, CaseIterable, Codable, Sendable {
    case smartPulse
    case every5s
    case every10s
    case every15s
    case every20s
    case continuous
    case airPodsOnly

    public var title: String {
        switch self {
        case .smartPulse: "Smart Pulse — 8s active / 18s reading (Default)"
        case .every5s: "Every 5 seconds (Fast Pulse)"
        case .every10s: "Every 10 seconds (Balanced Pulse)"
        case .every15s: "Every 15 seconds (Battery Saver)"
        case .every20s: "Every 20 seconds (Ultra Light)"
        case .continuous: "Every 2 seconds (Recommended Plugged In — High Camera CPU)"
        case .airPodsOnly: "AirPods Only (Zero Camera)"
        }
    }

    public static var pilotCases: [CheckSchedule] {
        allCases.filter { $0 != .airPodsOnly }
    }

    public var shortLabel: String {
        switch self {
        case .smartPulse: "Smart Pulse"
        case .every5s: "Every 5s"
        case .every10s: "Every 10s"
        case .every15s: "Every 15s"
        case .every20s: "Every 20s"
        case .continuous: "Continuous (2s)"
        case .airPodsOnly: "AirPods Only"
        }
    }

    public var usesCamera: Bool {
        self != .airPodsOnly
    }

    public var isPulsedCamera: Bool {
        switch self {
        case .smartPulse, .every5s, .every10s, .every15s, .every20s:
            return true
        case .continuous, .airPodsOnly:
            return false
        }
    }

    /// Returns the camera wake interval in seconds for pulsed schedules, factoring in recent keyboard/mouse activity
    /// and macOS Low Power Mode / thermal pressure.
    public func burstIntervalSeconds(hidIdleSec: TimeInterval, lowPowerOrWarm: Bool) -> TimeInterval {
        let base: TimeInterval
        switch self {
        case .smartPulse:
            base = (hidIdleSec < 12.0) ? 8.0 : 18.0
        case .every5s:
            base = 5.0
        case .every10s:
            base = 10.0
        case .every15s:
            base = 15.0
        case .every20s:
            base = 20.0
        case .continuous, .airPodsOnly:
            base = 2.0
        }
        return lowPowerOrWarm ? (base * 1.75) : base
    }
}

public enum HoldDuration: String, CaseIterable, Codable, Sendable {
    case snappy
    case balanced
    case forgiving

    public var title: String {
        switch self {
        case .snappy: "1.5 seconds (Snappy)"
        case .balanced: "2.0 seconds (Balanced)"
        case .forgiving: "3.5 seconds (Forgiving)"
        }
    }

    public var seconds: TimeInterval {
        switch self {
        case .snappy: 1.5
        case .balanced: 2.0
        case .forgiving: 3.5
        }
    }
}

public enum AlertStyle: String, CaseIterable, Codable, Sendable {
    case edgeVignette
    case neonFrame
    case topBeam
    case cornerBeacons
    case progressiveBlur
    case cinemaDim
    case menuBarOnly

    public var title: String {
        switch self {
        case .edgeVignette: "Soft Edge Glow"
        case .neonFrame: "Breathing Neon Frame"
        case .topBeam: "Top Horizon Beam"
        case .cornerBeacons: "Corner Beacons"
        case .progressiveBlur: "Gentle Screen Blur"
        case .cinemaDim: "Cinema Focus Dim"
        case .menuBarOnly: "Menu Bar Only"
        }
    }
}

public enum AlertColorPreset: String, CaseIterable, Codable, Sendable {
    case amber
    case crimson
    case cyan
    case emerald
    case violet
    case magenta
    case iceWhite
    case custom

    public var title: String {
        switch self {
        case .amber: "Warm Amber"
        case .crimson: "Crimson Pulse"
        case .cyan: "Electric Cyan"
        case .emerald: "Emerald Mint"
        case .violet: "Studio Violet"
        case .magenta: "Neon Magenta"
        case .iceWhite: "Ice White"
        case .custom: "Custom Color…"
        }
    }

    /// Preset presets shown as quick swatches (excludes `.custom` wheel button).
    public static var swatches: [AlertColorPreset] {
        [.amber, .crimson, .cyan, .emerald, .violet, .magenta, .iceWhite]
    }

    public var defaultHex: String {
        switch self {
        case .amber: "#FF8C1E"
        case .crimson: "#FF3B4E"
        case .cyan: "#00D4FF"
        case .emerald: "#22E08A"
        case .violet: "#A855F7"
        case .magenta: "#FF2E97"
        case .iceWhite: "#EEF4FF"
        case .custom: "#FF8C1E"
        }
    }
}

public struct AlertRGB: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = min(1.0, max(0.0, r))
        self.g = min(1.0, max(0.0, g))
        self.b = min(1.0, max(0.0, b))
    }

    public var hexString: String {
        String(
            format: "#%02X%02X%02X",
            Int(round(r * 255.0)),
            Int(round(g * 255.0)),
            Int(round(b * 255.0))
        )
    }

    public static func fromHex(_ hex: String) -> AlertRGB? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        return AlertRGB(
            r: Double((value >> 16) & 0xFF) / 255.0,
            g: Double((value >> 8) & 0xFF) / 255.0,
            b: Double(value & 0xFF) / 255.0
        )
    }

    public func toHSB() -> (h: Double, s: Double, b: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let bVal = maxC
        let sVal = maxC > 0 ? (delta / maxC) : 0
        var hVal = 0.0
        if delta > 1e-6 {
            if maxC == r {
                hVal = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
            } else if maxC == g {
                hVal = ((b - r) / delta) + 2.0
            } else {
                hVal = ((r - g) / delta) + 4.0
            }
            hVal /= 6.0
            if hVal < 0 { hVal += 1.0 }
        }
        return (hVal, sVal, bVal)
    }

    public static func fromHSB(h: Double, s: Double, b: Double) -> AlertRGB {
        let hue = (h.truncatingRemainder(dividingBy: 1.0) + 1.0).truncatingRemainder(dividingBy: 1.0)
        let sat = min(1.0, max(0.0, s))
        let bri = min(1.0, max(0.0, b))
        let c = bri * sat
        let x = c * (1.0 - abs((hue * 6.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = bri - c
        let (r1, g1, b1): (Double, Double, Double) = switch Int(floor(hue * 6.0)) % 6 {
        case 0: (c, x, 0)
        case 1: (x, c, 0)
        case 2: (0, c, x)
        case 3: (0, x, c)
        case 4: (x, 0, c)
        default: (c, 0, x)
        }
        return AlertRGB(r: r1 + m, g: g1 + m, b: b1 + m)
    }
}

public enum MeterColorMode: String, CaseIterable, Codable, Sendable {
    case trafficLight
    case primaryTiers

    public var title: String {
        switch self {
        case .trafficLight: "Green / Yellow / Red"
        case .primaryTiers: "3-Tier Primary"
        }
    }
}

public enum SeverityTier: String, Equatable, Sendable {
    case good
    case warning
    case critical

    public static func from(progress: Double) -> SeverityTier {
        if progress >= 1.0 { return .critical }
        if progress >= 0.65 { return .warning }
        return .good
    }
}

public struct ThreeTierPalette: Equatable, Sendable {
    public let good: AlertRGB
    public let warning: AlertRGB
    public let critical: AlertRGB

    public func color(for tier: SeverityTier) -> AlertRGB {
        switch tier {
        case .good: good
        case .warning: warning
        case .critical: critical
        }
    }

    public static func resolve(mode: MeterColorMode, primary: AlertRGB) -> ThreeTierPalette {
        switch mode {
        case .trafficLight:
            return ThreeTierPalette(
                good: AlertRGB(r: 0.133, g: 0.827, b: 0.478),     // #22D37A emerald green
                warning: AlertRGB(r: 0.980, g: 0.800, b: 0.082),  // #FACC15 vivid yellow
                critical: AlertRGB(r: 1.000, g: 0.231, b: 0.306)  // #FF3B4E signal red
            )
        case .primaryTiers:
            let (h, s, b) = primary.toHSB()
            // Handle near-achromatic colors (like Ice White) with a clean luminance ramp.
            if s < 0.14 {
                return ThreeTierPalette(
                    good: AlertRGB(r: 0.56, g: 0.64, b: 0.72),
                    warning: AlertRGB(r: 0.82, g: 0.88, b: 0.96),
                    critical: AlertRGB(r: 1.00, g: 1.00, b: 1.00)
                )
            }
            let goodHue = Self.wrapHue(h - 0.08)
            let warnHue = Self.wrapHue(h + 0.04)
            let critHue = Self.wrapHue(h - 0.02)
            return ThreeTierPalette(
                good: AlertRGB.fromHSB(h: goodHue, s: max(0.24, s * 0.36), b: min(0.90, max(0.68, b * 0.82))),
                warning: AlertRGB.fromHSB(h: warnHue, s: min(0.92, max(0.58, s * 0.78)), b: min(0.98, max(0.84, b * 0.96))),
                critical: AlertRGB.fromHSB(h: critHue, s: 1.0, b: min(1.0, max(0.92, b)))
            )
        }
    }

    private static func wrapHue(_ h: Double) -> Double {
        let mod = h.truncatingRemainder(dividingBy: 1.0)
        return mod < 0 ? mod + 1.0 : mod
    }
}

public enum LiveMeterDrawer: String, Codable, Sendable {
    case none
    case tune
    case logs
}

public struct DecisionTraceEntry: Equatable, Sendable {
    public let id: UInt64
    public let timestamp: Date
    public let tag: String
    public let tier: SeverityTier
    public let message: String

    public init(id: UInt64, timestamp: Date, tag: String, tier: SeverityTier, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.tag = tag
        self.tier = tier
        self.message = message
    }
}

public struct AlertAppearance: Codable, Equatable, Sendable {
    public var preset: AlertColorPreset
    public var customHex: String
    public var intensity: Double // 0.25 ... 1.0
    public var meterColorMode: MeterColorMode

    public init(
        preset: AlertColorPreset = .amber,
        customHex: String = "#FF8C1E",
        intensity: Double = 0.72,
        meterColorMode: MeterColorMode = .trafficLight
    ) {
        self.preset = preset
        self.customHex = customHex
        self.intensity = min(1.0, max(0.25, intensity))
        self.meterColorMode = meterColorMode
    }

    enum CodingKeys: String, CodingKey {
        case preset, customHex, intensity, meterColorMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.preset = (try? c.decode(AlertColorPreset.self, forKey: .preset)) ?? .amber
        self.customHex = (try? c.decode(String.self, forKey: .customHex)) ?? "#FF8C1E"
        let rawIntensity = (try? c.decode(Double.self, forKey: .intensity)) ?? 0.72
        let safeIntensity = rawIntensity.isFinite ? rawIntensity : 0.72
        self.intensity = min(1.0, max(0.25, safeIntensity))
        self.meterColorMode = (try? c.decode(MeterColorMode.self, forKey: .meterColorMode)) ?? .trafficLight
    }

    public var resolvedRGB: AlertRGB {
        let hex = (preset == .custom) ? customHex : preset.defaultHex
        return AlertRGB.fromHex(hex) ?? AlertRGB(r: 1.0, g: 0.55, b: 0.12)
    }

    public var meterPalette: ThreeTierPalette {
        ThreeTierPalette.resolve(mode: meterColorMode, primary: resolvedRGB)
    }
}

public enum SensitivityPreset: String, CaseIterable, Codable, Sendable {
    case strict
    case normal
    case relaxed

    public var title: String {
        switch self {
        case .strict: "Strict"
        case .normal: "Normal"
        case .relaxed: "Relaxed"
        }
    }

    /// Relative face scale growth over baseline that counts as leaning too close.
    public var distanceRatioThreshold: Double {
        switch self {
        case .strict: 1.12
        case .normal: 1.16
        case .relaxed: 1.24
        }
    }

    /// Normalized vertical drop in lid-compensated face midY (0...1 frame height) — triggers duck/slouch directly!
    public var verticalDropThreshold: Double {
        switch self {
        case .strict: 0.045
        case .normal: 0.060
        case .relaxed: 0.085
        }
    }

    /// Additional downward head tilt (radians, positive = chin dipping down) vs baseline.
    public var pitchDeltaThresholdRad: Double {
        switch self {
        case .strict: 0.14   // ~8 deg
        case .normal: 0.18   // ~10.3 deg
        case .relaxed: 0.24  // ~13.8 deg
        }
    }
}

public enum PostureIssue: String, Equatable, Sendable {
    case tooClose
    case slouching
    case tooCloseAndSlouching

    public var headline: String {
        switch self {
        case .tooClose: "Too close — lean back"
        case .slouching: "Hunched or ducked down — sit tall"
        case .tooCloseAndSlouching: "Too close & hunched — sit back tall"
        }
    }

    public var shortTag: String {
        switch self {
        case .tooClose: "Back up"
        case .slouching: "Sit tall"
        case .tooCloseAndSlouching: "Sit back"
        }
    }
}

public enum PauseReason: Equatable, Sendable {
    case userPaused
    case snoozed(until: Date)
    case idle
    case screenLocked
    case cameraInUse
    case lidClosed
    case thermalCritical
    case waitingForPermission
    case waitingForAirPods
    case tooCloseConflict
    case legacyAirPodsUnavailable
    case cameraCircuitBreakerTripped

    public var summary: String {
        switch self {
        case .userPaused:
            return "Paused"
        case .snoozed(let until):
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60)))
            return "Snoozed (\(mins)m left)"
        case .idle:
            return "Paused — away from keyboard"
        case .screenLocked:
            return "Paused — display asleep or locked"
        case .cameraInUse:
            return "Paused — camera in use by another app"
        case .lidClosed:
            return "Paused — laptop lid closed"
        case .thermalCritical:
            return "Paused — cooling down"
        case .waitingForPermission:
            return "Camera access needed"
        case .waitingForAirPods:
            return "Waiting for AirPods"
        case .tooCloseConflict:
            return "Paused — TooClose is running"
        case .legacyAirPodsUnavailable:
            return "Paused — AirPods Only is not included in v0.4.0"
        case .cameraCircuitBreakerTripped:
            return "Paused — camera error (click Retry Camera)"
        }
    }
}

public struct VisionSample: Sendable, Equatable {
    public let timestamp: Date
    public let faceScale: Double           // Aspect-normalized sqrt(width * height)
    public let faceHeight: Double          // Normalized 0...1
    public let faceMidY: Double            // Normalized 0...1 (0 = bottom, 1 = top)
    public let faceMinY: Double            // Normalized bottom edge of face (detects bottom-edge duck clip)
    public let pitchRad: Double            // Positive = nodding down
    public let yawRad: Double              // Radians from camera normal
    public let rollRad: Double             // Head tilt sideways
    public let lidAngleDeg: Double?        // MacBook hinge angle in degrees
    public let inferenceMs: Double
    public let hasValidPose: Bool

    public init(
        timestamp: Date,
        faceScale: Double? = nil,
        faceHeight: Double,
        faceMidY: Double,
        faceMinY: Double? = nil,
        pitchRad: Double,
        yawRad: Double,
        rollRad: Double,
        lidAngleDeg: Double? = nil,
        inferenceMs: Double = 0,
        hasValidPose: Bool = true
    ) {
        self.timestamp = timestamp
        self.faceScale = faceScale ?? faceHeight
        self.faceHeight = faceHeight
        self.faceMidY = faceMidY
        self.faceMinY = faceMinY ?? max(0.0, faceMidY - faceHeight / 2.0)
        self.pitchRad = pitchRad
        self.yawRad = yawRad
        self.rollRad = rollRad
        self.lidAngleDeg = lidAngleDeg
        self.inferenceMs = inferenceMs
        self.hasValidPose = hasValidPose
    }
}

public struct HeadphoneSample: Sendable, Equatable {
    public let timestamp: Date
    public let pitchRad: Double            // Positive = tilting head forward/down
    public let rollRad: Double

    public init(timestamp: Date, pitchRad: Double, rollRad: Double) {
        self.timestamp = timestamp
        self.pitchRad = pitchRad
        self.rollRad = rollRad
    }
}

public struct CameraBaseline: Codable, Equatable, Sendable {
    public let faceScale: Double?
    public let faceHeight: Double
    public let midY: Double
    public let pitchRad: Double
    public let lidAngleDeg: Double?

    public var effectiveScale: Double {
        faceScale ?? faceHeight
    }

    public var isValid: Bool {
        guard effectiveScale.isFinite, (0.03...1.5).contains(effectiveScale),
              faceHeight.isFinite, (0.03...1.5).contains(faceHeight),
              midY.isFinite, (0.0...1.0).contains(midY),
              pitchRad.isFinite, abs(pitchRad) <= .pi else {
            return false
        }
        if let lid = lidAngleDeg {
            return lid.isFinite && (0.0...185.0).contains(lid)
        }
        return true
    }

    public init(
        faceScale: Double,
        faceHeight: Double,
        midY: Double,
        pitchRad: Double,
        lidAngleDeg: Double?
    ) {
        self.faceScale = faceScale
        self.faceHeight = faceHeight
        self.midY = midY
        self.pitchRad = pitchRad
        self.lidAngleDeg = lidAngleDeg
    }
}

public struct CalibrationBaseline: Codable, Equatable, Sendable {
    public let camera: CameraBaseline?
    public let airPodsPitchRad: Double?
    public let calibratedAt: Date

    public init(
        camera: CameraBaseline?,
        airPodsPitchRad: Double? = nil,
        calibratedAt: Date
    ) {
        self.camera = camera
        self.airPodsPitchRad = airPodsPitchRad
        self.calibratedAt = calibratedAt
    }

    public func updatingCamera(_ camera: CameraBaseline, at date: Date) -> CalibrationBaseline {
        CalibrationBaseline(
            camera: camera,
            airPodsPitchRad: airPodsPitchRad,
            calibratedAt: date
        )
    }

    public func updatingAirPodsPitch(_ pitchRad: Double, at date: Date) -> CalibrationBaseline {
        CalibrationBaseline(
            camera: camera,
            airPodsPitchRad: pitchRad,
            calibratedAt: date
        )
    }

    public func hasBaseline(for schedule: CheckSchedule) -> Bool {
        if schedule.usesCamera {
            return camera != nil
        }
        return airPodsPitchRad != nil
    }

    public var isValidForStorage: Bool {
        guard camera?.isValid ?? true else { return false }
        if let airPodsPitchRad {
            return airPodsPitchRad.isFinite && abs(airPodsPitchRad) <= .pi
        }
        return true
    }
}

public enum PostureState: Equatable, Sendable {
    case uncalibrated
    case calibrating(collected: Int, needed: Int)
    case good
    case confirming(issue: PostureIssue, since: Date, severity: Double)
    case alerting(issue: PostureIssue, severity: Double)
    case paused(PauseReason)

    public var plainEnglishStatus: String {
        switch self {
        case .uncalibrated:
            return "Not calibrated — sit upright and click Calibrate"
        case .calibrating(let collected, let needed):
            return "Calibrating (\(collected)/\(needed)) — sit comfortably upright…"
        case .good:
            return "Posture looks good"
        case .confirming(let issue, _, _):
            return "Holding check: \(issue.shortTag)…"
        case .alerting(let issue, _):
            return issue.headline
        case .paused(let reason):
            return reason.summary
        }
    }

    public var isAlerting: Bool {
        if case .alerting = self { return true }
        return false
    }

    /// True when the capture loop should stay warm at ~2 Hz so confirmation & clearing are instant.
    public var wantsFastTracking: Bool {
        switch self {
        case .calibrating, .confirming, .alerting:
            return true
        case .uncalibrated, .good, .paused:
            return false
        }
    }
}

public struct PostureMetricsSnapshot: Equatable, Sendable {
    public let distanceChangePercent: Double       // e.g., +18% means closer than baseline
    public let distanceProgress: Double            // 0...1+ relative to current threshold
    public let verticalDrop: Double                // Positive = head lower than baseline (0...1 frame units)
    public let duckProgress: Double                // 0...1+ relative to current duck/slouch threshold
    public let pitchDeltaDeg: Double
    public let pitchProgress: Double               // 0...1+ relative to current head-tilt threshold
    public let yawDeg: Double                      // Horizontal turn angle for 2D radar
    public let clippedBottomEdge: Bool
    public let faceLostAfterDuck: Bool
    public let lidAngleDeg: Double?
    public let lidDeltaDeg: Double?
    public let suggestRecalibration: Bool
    public let inferenceMs: Double
    public let lastUpdated: Date

    public init(
        distanceChangePercent: Double,
        distanceProgress: Double,
        verticalDrop: Double,
        duckProgress: Double,
        pitchDeltaDeg: Double,
        pitchProgress: Double = 0,
        yawDeg: Double = 0,
        clippedBottomEdge: Bool,
        faceLostAfterDuck: Bool,
        lidAngleDeg: Double?,
        lidDeltaDeg: Double?,
        suggestRecalibration: Bool,
        inferenceMs: Double,
        lastUpdated: Date
    ) {
        self.distanceChangePercent = distanceChangePercent
        self.distanceProgress = distanceProgress
        self.verticalDrop = verticalDrop
        self.duckProgress = duckProgress
        self.pitchDeltaDeg = pitchDeltaDeg
        self.pitchProgress = pitchProgress
        self.yawDeg = yawDeg
        self.clippedBottomEdge = clippedBottomEdge
        self.faceLostAfterDuck = faceLostAfterDuck
        self.lidAngleDeg = lidAngleDeg
        self.lidDeltaDeg = lidDeltaDeg
        self.suggestRecalibration = suggestRecalibration
        self.inferenceMs = inferenceMs
        self.lastUpdated = lastUpdated
    }
}
