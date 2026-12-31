import CoreGraphics
import Foundation
import CheckYoSelfCore

@MainActor
public final class SettingsStore {
    private let defaults: UserDefaults

    public enum Keys {
        public static let checkSchedule = "checkyoself.checkSchedule"
        public static let holdDuration = "checkyoself.holdDuration"
        public static let alertStyle = "checkyoself.alertStyle"
        public static let alertAppearance = "checkyoself.alertAppearance"
        public static let sensitivity = "checkyoself.sensitivity"
        public static let baseline = "checkyoself.baseline"
        public static let liveMeterDrawer = "checkyoself.liveMeterDrawer"
        public static let hasSeenWelcome = "checkyoself.hasSeenWelcome"
        public static let liveMeterOriginX = "checkyoself.liveMeterOriginX"
        public static let liveMeterOriginY = "checkyoself.liveMeterOriginY"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var checkSchedule: CheckSchedule {
        get {
            guard let raw = defaults.string(forKey: Keys.checkSchedule),
                  let schedule = CheckSchedule(rawValue: raw) else {
                return .smartPulse
            }
            return schedule
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.checkSchedule) }
    }

    public var holdDuration: HoldDuration {
        get {
            guard let raw = defaults.string(forKey: Keys.holdDuration),
                  let hold = HoldDuration(rawValue: raw) else {
                return .balanced
            }
            return hold
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.holdDuration) }
    }

    public var alertStyle: AlertStyle {
        get {
            guard let raw = defaults.string(forKey: Keys.alertStyle),
                  let style = AlertStyle(rawValue: raw) else {
                return .edgeVignette
            }
            return style
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.alertStyle) }
    }

    public var alertAppearance: AlertAppearance {
        get {
            guard let data = defaults.data(forKey: Keys.alertAppearance),
                  let decoded = try? JSONDecoder().decode(AlertAppearance.self, from: data) else {
                return AlertAppearance()
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Keys.alertAppearance)
            }
        }
    }

    public var sensitivity: SensitivityPreset {
        get {
            guard let raw = defaults.string(forKey: Keys.sensitivity),
                  let preset = SensitivityPreset(rawValue: raw) else {
                return .normal
            }
            return preset
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.sensitivity) }
    }

    public var liveMeterDrawer: LiveMeterDrawer {
        get {
            guard let raw = defaults.string(forKey: Keys.liveMeterDrawer),
                  let drawer = LiveMeterDrawer(rawValue: raw) else {
                return .none
            }
            return drawer
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.liveMeterDrawer) }
    }

    public var hasSeenWelcome: Bool {
        get { defaults.bool(forKey: Keys.hasSeenWelcome) }
        set { defaults.set(newValue, forKey: Keys.hasSeenWelcome) }
    }

    public var liveMeterOrigin: CGPoint? {
        get {
            guard defaults.object(forKey: Keys.liveMeterOriginX) != nil,
                  defaults.object(forKey: Keys.liveMeterOriginY) != nil else {
                return nil
            }
            let x = defaults.double(forKey: Keys.liveMeterOriginX)
            let y = defaults.double(forKey: Keys.liveMeterOriginY)
            guard x.isFinite && y.isFinite else { return nil }
            return CGPoint(x: x, y: y)
        }
        set {
            if let pt = newValue, pt.x.isFinite, pt.y.isFinite {
                defaults.set(Double(pt.x), forKey: Keys.liveMeterOriginX)
                defaults.set(Double(pt.y), forKey: Keys.liveMeterOriginY)
            } else {
                defaults.removeObject(forKey: Keys.liveMeterOriginX)
                defaults.removeObject(forKey: Keys.liveMeterOriginY)
            }
        }
    }

    /// Reads the stored calibration baseline, returning `nil` if absent, corrupt, or failing bounds checks.
    public var baseline: CalibrationBaseline? {
        guard let data = defaults.data(forKey: Keys.baseline),
              let decoded = try? JSONDecoder().decode(CalibrationBaseline.self, from: data),
              decoded.isValidForStorage else {
            return nil
        }
        return decoded
    }

    /// Validates and saves a calibration baseline. Returns `false` on bounds or encode errors WITHOUT
    /// deleting any previously stored valid baseline.
    @discardableResult
    public func setBaseline(_ value: CalibrationBaseline) -> Bool {
        guard value.isValidForStorage else {
            AppLogger.lifecycle.error("Rejected invalid calibration baseline; preserving existing baseline.")
            return false
        }
        do {
            let data = try JSONEncoder().encode(value)
            defaults.set(data, forKey: Keys.baseline)
            return true
        } catch {
            AppLogger.lifecycle.error("Failed to encode calibration baseline: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Explicitly removes the stored calibration baseline (used by `Reset Calibration`).
    public func clearBaseline() {
        defaults.removeObject(forKey: Keys.baseline)
    }
}
